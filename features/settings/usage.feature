# Sources:
#   https://github.com/pingdotgg/t3code/pull/37241
#   https://github.com/pingdotgg/t3code/pull/37238
#   https://github.com/pingdotgg/t3code/pull/25755
#   https://github.com/pingdotgg/t3code/pull/24940
#   https://github.com/pingdotgg/t3code/pull/23768
#   https://github.com/pingdotgg/t3code/pull/21939
#   https://github.com/pingdotgg/t3code/pull/24630
#   https://github.com/pingdotgg/t3code/pull/25214
#   https://github.com/pingdotgg/t3code/pull/23411
#   https://github.com/pingdotgg/t3code/pull/22443
#   https://github.com/pingdotgg/t3code/pull/24834
#   https://github.com/pingdotgg/t3code/pull/17055
#   https://github.com/pingdotgg/t3code/pull/22936
#   https://github.com/pingdotgg/t3code/pull/21055
#   https://github.com/pingdotgg/t3code/pull/19245
#   https://github.com/pingdotgg/t3code/pull/20349
#   https://github.com/pingdotgg/t3code/pull/14477
#   https://github.com/pingdotgg/t3code/pull/15575
#   https://github.com/pingdotgg/t3code/pull/14672
#   https://github.com/pingdotgg/t3code/pull/17759
#   https://github.com/pingdotgg/t3code/pull/16970
#   https://github.com/pingdotgg/t3code/pull/17147
#   https://github.com/pingdotgg/t3code/pull/17869
#   https://github.com/pingdotgg/t3code/pull/10076
#   https://github.com/pingdotgg/t3code/pull/8208
#   https://github.com/pingdotgg/t3code/pull/13991
#   https://github.com/pingdotgg/t3code/pull/10158
#   docs/user/usage.md
#   apps/server-ex/lib/hal_c2/usage.ex (server.getUsageSummary, transcript sources, scan cache)
#   apps/server-ex/lib/hal_c2/usage/aggregator.ex (de-duplication, day and hour buckets)
#   apps/server-ex/lib/hal_c2/usage/pricing.ex (LiteLLM rates, server.refreshUsageRates, usagePriceOverrides)
#   apps/server-ex/lib/hal_c2/provider_usage_limits.ex (limits, consumeResetCredit)
#   apps/server-ex/test/mc_parity_test.exs (usage summary and rates, consumeResetCredit aligned)
#   packages/contracts/src/usage.ts
#   packages/contracts/src/providerUsageLimits.ts
#   packages/contracts/src/rpc.ts (server.getUsageSummary, server.refreshUsageRates, server.consumeResetCredit)
#   apps/web/src/components/usage/UsagePage.tsx
#   packages/shared/src/usageFormat.ts (token, percentage and day labels)
#   packages/qml/HalC2/Bricks/Sidebar.qml (usage.open entry)
#   apps/desktop-qt/src/native/UsageController.cpp, packages/qml/HalC2/Bricks/UsagePage.qml
#   packages/qml/HalC2/Bricks/UsageChart.qml (the chart)
#   apps/desktop-qt/tests/tst_UsagePage.qml (backing out of a reset credit, not yet a scenario; the chart's hover)
#   apps/web/src/components/usage/UsageLimits.tsx (reset credits)
#   apps/web/src/components/usage/usageBreakdown.ts, apps/web/src/components/usage/UsageProviderChart.tsx (model and day breakdown, chart)
#   apps/web/src/components/usage/UsagePriceOverrides.tsx, apps/web/src/components/usage/usagePriceTable.ts (model prices dialog)
#   apps/web/src/components/usage/usagePriceTargets.ts (per-environment save results)
#   apps/web/src/components/usage/usagePagePreferences.ts (environment subset)
#   apps/web/src/components/usage/UsageLimitsPooled.tsx (account chips)
#   packages/shared/src/usageMerge.ts, packages/shared/src/usageLimits.ts
#   https://github.com/pingdotgg/t3code/pull/15108
#   https://github.com/pingdotgg/t3code/pull/22558
#   https://github.com/pingdotgg/t3code/pull/33993
#   https://github.com/pingdotgg/t3code/pull/29366
#   https://github.com/pingdotgg/t3code/pull/35634

Feature: Usage and limits
  Usage adds up token use and estimated cost from each provider's local
  session history, and shows how much of each provider's rate limits is left.
  Cost is an API-equivalent estimate, not a bill.

  Rule: The MC summarises usage from session history

    @mc
    Scenario: Usage combines every supported provider's history
      Given Codex, Claude Code and Grok have session history on the machine
      When a client asks for the usage summary
      Then the summary has tokens, cache savings and estimated cost per model

    # The clients' half is "Cost breaks down by token type and speed" below.
    @mc
    Scenario: The summary splits each cost by speed and token type
      Given Claude Code has history at standard and Fast speed, and a turn whose cost it reported itself
      When a client asks for the usage summary
      Then each speed's cost is split by token type, and the parts add up to the model's cost
      And the reported cost is named as not split

    # Upstream #22443: Muse Code history was not counted.
    @backlog @mc @plugin-muse @priority-low
    Scenario: Muse Code history counts in usage
      Given Muse Code has session history on the machine, with child sessions and automated reviews
      When a client asks for the usage summary
      Then that history is counted, priced by its models
      And a model without a price is listed as unpriced

    @mc
    Scenario: A provider home moved by environment variable is found
      Given Claude Code keeps its history under a custom config directory
      When a client asks for the usage summary
      Then that history is counted

    @mc
    Scenario: Two accounts that share a history directory count once
      Given two Codex accounts point at the same history directory
      When a client asks for the usage summary
      Then that history is counted once

    @mc
    Scenario: Resumed and forked sessions are not counted twice
      Given a Claude session was resumed into a new transcript
      When a client asks for the usage summary
      Then the repeated turns count once

    # Upstream #22558: a Codex session resumed in a new process starts its counters again;
    # its first request was dropped as inconsistent and its cost lost.
    @mc @plugin-codex
    Scenario: A Codex session resumed in a new process counts its first request
      Given a Codex session was resumed later in a new Codex process
      When a client asks for the usage summary
      Then the first request after the resume is counted and priced
      And usage reports no skipped records

    # Upstream #22558: after a context compaction Codex records the new context size with no
    # input or output; that is not a request and not a malformed record.
    @mc @plugin-codex
    Scenario: A Codex compaction is not counted as a request or a bad record
      Given a Codex session compacted its context
      When a client asks for the usage summary
      Then the compaction is not counted as a request
      And usage reports no skipped records

    # Upstream #14672: Claude's "<synthetic>" placeholder is not listed as a model, cached or not.
    @mc
    Scenario: Claude's local error replies are not counted as a model
      Given Claude Code's history holds a local error reply beside a real model's replies
      When a client asks for the usage summary
      Then only the real model is listed

    @mc
    Scenario: A second scan only reads what changed
      Given the MC has scanned the history once
      And one transcript has grown since
      When a client asks for the usage summary again
      Then only the new lines of that transcript are read

    @mc
    Scenario: History the provider deleted still counts for 90 days
      Given a transcript that was scanned and then removed by its CLI
      When a client asks for the usage summary within 90 days
      Then its usage is still counted

    @mc
    Scenario Outline: Usage is bucketed in the user's time zone
      When a client asks for <granularity> usage in "<zone>"
      Then the buckets start at <boundary> in "<zone>"

      # Hourly buckets start at the window start plus whole hours (both servers and the clients' minute-aligned 24-hour window), not at the top of the hour.
      Examples:
        | granularity | zone               | boundary                        |
        | daily       | Atlantic/Reykjavik | midnight                        |
        | hourly      | America/New_York   | each hour from the window start |

    @mc
    Scenario: An unknown time zone falls back to UTC
      When a client asks for daily usage in "Mars/Olympus"
      Then the buckets are in UTC

    # Upstream #17759: OpenCode usage is read from each instance's own data folder.
    @mc @plugin-opencode
    Scenario: OpenCode instances with their own data folders are each counted
      Given two OpenCode instances whose environments point at different data folders
      When a client asks for the usage summary
      Then the history of both folders is counted
      And a folder both instances share is counted once

    # Upstream #29366: Codex rollout entries whose cumulative counters rewound to an earlier snapshot were dropped as negative deltas and left a permanent missing-usage warning.
    @mc
    Scenario: Codex usage bills a request whose cumulative counters rewind to an earlier snapshot
      Given a Codex rollout records a request whose cumulative token total is lower than the previous snapshot and differs from its last-turn total
      When the MC summarises usage from session history
      Then the request's token usage is billed instead of being rejected
      And the Usage page does not keep a permanent missing-usage warning for that request

  @priority-low
  Rule: Prices

    @mc
    Scenario: Prices keep working offline
      Given the MC fetched model prices yesterday
      And the machine is offline
      When a client asks for the usage summary
      Then costs use the saved prices

    @mc
    Scenario: Refreshing prices fetches them again
      When the user refreshes usage prices
      Then the MC fetches the latest model prices

    @mc
    Scenario: A custom model price replaces automatic pricing
      Given the user saved a price for "my-model" of 1 USD input and 4 USD output per million tokens
      When a client asks for the usage summary
      Then "my-model" costs are estimated at those rates

    # The model prices dialog: its finer points are the backlog scenarios below.
    @desktop @backlog-desktop
    Scenario: The user sets a model's price from Usage
      Given the user views cost for the past 7 days
      When the user opens model prices
      Then each model lists its input, output and cache rates and where they come from
      When the user sets a custom input and output rate for one model
      Then that model's cost uses the custom rates

    @shared @backlog-desktop @backlog-mobile
    Scenario: A custom price with no cache rates uses the input rate
      When the user sets only input and output prices for a model
      Then cache reads and writes are priced at the input rate

    @shared @backlog-desktop @backlog-mobile
    Scenario: Resetting a model to automatic pricing can be undone before saving
      Given a model with a custom price
      When the user resets it to automatic
      And the user discards the change
      Then the custom price remains

    @shared @backlog-desktop @backlog-mobile
    Scenario: A price saved to several environments reports each result
      Given the user applies a price to "laptop" and "server"
      And "server" is unreachable
      When the user saves the price
      Then "laptop" reports saved and "server" reports not saved
      And retrying only saves to "server"

    # Legacy: apps/web/src/components/usage/usagePriceTargets.ts, UsagePriceOverrides.tsx
    @desktop @tui @backlog-desktop
    Scenario: A price save an environment refuses says to try again
      Given the user applies a price to "laptop"
      And "laptop" refuses the change
      When the user saves the price
      Then "laptop" reports "Not saved · Could not save. Try again."
      And the staged price is kept for another try

    @desktop @tui @backlog-desktop
    Scenario: An environment removed before a retry is reported as removed
      Given a price could not be saved to "server"
      And the user removed "server" from this app
      When the user retries the failed saves
      Then "server" reports "Not saved · Environment removed"

    @desktop @tui @backlog-desktop
    Scenario: Model prices say so when no environment is connected
      Given no environment is connected
      When the user opens model prices
      Then the user is told to connect an environment to set model prices

    @desktop @tui @backlog-desktop
    Scenario: An environment with no custom prices says how to add one
      Given the selected environment has no custom prices
      When the user opens model prices
      Then the user is told there are no custom prices and that a row overrides automatic pricing

    @shared @backlog-desktop @backlog-mobile
    Scenario: Environments with different prices show the price as mixed
      Given "laptop" and "server" have different prices for "my-model"
      When the user views prices for all environments
      Then the price for "my-model" shows as mixed

    # Upstream #23768: a price edit saved to one environment, skipped another where the model maps to another model, and reported both saved.
    @shared @backlog-desktop @backlog-mobile
    Scenario: A price cannot be saved to an environment where the model is mapped
      Given "my-model" has its own price on "laptop" and maps to "other-model" on "server"
      When the user edits the price of "my-model" for "laptop" and "server"
      Then the user is told "server" still maps the model, to remove it from the environments the price applies to or clear its mapping first
      And the price cannot be saved until that is resolved

    @desktop @tui @backlog-desktop
    Scenario Outline: A model price that is incomplete or invalid is not saved
      Given the user is adding a price for a model
      When the user enters <entry>
      Then the user is told "<message>"
      And nothing is saved

      Examples:
        | entry                                  | message                                      |
        | no model ID                            | Enter a model ID.                            |
        | an output rate but no input rate       | Input is required on laptop.                 |
        | a negative output rate                 | Use non-negative numbers for prices.         |

    # Upstream #19245: custom price cells take only numbers, so letters never reach a rate.
    @backlog @desktop
    Scenario: A model's price takes only a number
      Given the user is adding a price for a model
      When the user types "abc" as its input rate
      Then the input rate stays empty
      When the user types "2.5"
      Then the input rate is 2.5

    # Upstream #21939: a comma works as the decimal separator in price cells; more than one
    # separator is still refused.
    @backlog @desktop @priority-low
    Scenario Outline: A model's price takes a comma as the decimal separator
      Given the user is adding a price for a model
      When the user enters "<typed>" as its input rate and saves
      Then <result>

      Examples:
        | typed | result                                                    |
        | 2,5   | the input rate is saved as 2.5                            |
        | 0,075 | the input rate is saved as 0.075                          |
        | 1,2,3 | the user is told "Use non-negative numbers for prices."   |

    @desktop @tui @backlog-desktop
    Scenario: A model that already has a price row is edited there
      Given "my-model" already has a custom price
      When the user adds a new price for "my-model"
      Then the user is told "This model already has a row. Edit its prices there."

    @desktop @tui @backlog-desktop
    Scenario: An explicit zero cache rate means free
      When the user sets a cache read rate of 0 for a model
      Then cache reads of that model cost nothing
      And a blank cache rate still uses the input rate

    @backlog @desktop
    Scenario Outline: An environment whose prices cannot be changed says why
      Given an environment that <state>
      When the user opens model prices
      Then that environment is marked "<reason>"
      And the other environments can still be saved

      Examples:
        | state                                    | reason                      |
        | is offline                               | Offline                     |
        | has not sent its settings yet            | Prices not loaded           |
        | runs a server that cannot set prices     | Update server to edit prices |
        | is still checking this session's access  | Checking permissions…       |
        | this session may only read               | Read-only access            |

    @backlog @desktop
    Scenario: Environments are chosen before prices are shown
      Given no environment is selected
      When the user opens model prices
      Then the user is asked to select an environment to see and change its model prices

    # Upstream #21055: model prices fall back to GitHub's API.
    @mc
    Scenario: Prices are fetched another way when the usual address cannot be reached
      Given the address the MC fetches model prices from cannot be reached
      When the user refreshes usage prices
      Then the MC fetches the prices through GitHub's API
      And if that fails too, costs keep using the saved prices

    # Upstream #24834: Antigravity's Gemini 4 Argon usage was "Unpriced": a price source listing
    # the model under several providers, only some with a fast tier, was read as a conflict.
    @mc @priority-low
    Scenario: A model listed with and without a fast tier still has a price
      Given the price list has "gemini-4-argon" twice at one base rate, once with a fast tier
      When the MC reads usage of "gemini-4-argon"
      Then the usage is priced at that base rate

    # Upstream #24834
    @backlog @mc @plugin-antigravity @priority-low
    Scenario Outline: A model named with its thinking level is priced as its model
      Given Antigravity recorded usage of "<model>"
      When the user opens Usage
      Then "<model>" is listed on its own row, priced at the rate of "gemini-4-argon"

      Examples:
        | model                  |
        | gemini-4-argon-low     |
        | gemini-4-argon-medium  |
        | gemini-4-argon-high    |

    # Upstream #25755: opening Custom model prices via Set price flagged missing prices before the user typed anything.
    @backlog @desktop @priority-low
    Scenario: Setting a price on an unpriced model does not flag errors before a price is entered
      Given an unpriced model is shown on the Usage page
      When the user chooses "Set price"
      Then the Custom model prices dialog opens with the model ID filled in and Save disabled
      And no validation error is flagged until the user attempts to save or enters an invalid value


  Rule: Reading usage

    @shared
    Scenario Outline: The user reads usage over a window
      When the user views <metric> for the past <window>
      Then the numbers cover that window

      Examples:
        | metric | window  |
        | cost   | 24 hours |
        | tokens | 7 days  |
        | cost   | 90 days |

    @shared
    Scenario: Usage from several environments arrives as each finishes scanning
      Given "laptop" is still scanning and "server" has finished
      When the user views usage for all environments
      Then "server" usage is shown
      And "laptop" is shown as still scanning

    @desktop @backlog-desktop @priority-low
    Scenario: Usage shows one loading state until the first answer
      Given the first scan of session history is still running
      When the user views usage for the cost metric
      Then "Reading session history…" is the only thing shown, with no empty breakdown headings

    @shared
    Scenario: An environment that cannot report usage is named
      Given "server" is offline
      When the user views usage for all environments
      Then the user is told some environments could not report usage

    @shared
    Scenario: Usage remembers the view the user last chose
      Given the user switched usage to tokens
      When the user opens usage again
      Then it shows tokens

    @shared @priority-low
    Scenario: An environment on an older server is left out of the totals
      Given "server" runs an older server version
      When the user views usage for all environments
      Then usage says "server runs an older server version and is excluded from totals."
      And the usage of "server" is not counted

    # Upstream #8208: an environment on a newer usage contract than this app is left out, and the
    # notice says the app is the side that is behind.
    @shared @priority-low
    Scenario: An environment on a newer usage format is left out and the app is named as behind
      Given "server" reports usage in a newer format than this app reads
      When the user views usage for all environments
      Then usage says this app must be updated to show "server"
      And the usage of "server" is not counted

    # Upstream #10076: a provider this app does not know leaves the rest of the usage shown.
    @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario: A provider this app does not know leaves the rest of usage shown
      Given "server" reports usage for a provider this app does not know, alongside Claude
      When the user views usage for all environments
      Then the Claude usage of "server" is shown
      And the unknown provider's usage is left out

    # Upstream #13991: a cost estimate says what share of its window has no price.
    @shared @backlog-desktop @backlog-mobile
    Scenario: A cost estimate says what share of its window has no price
      Given some usage in the past 90 days has no price
      When the user views cost for the past 90 days
      Then the cost is labelled as an API estimate
      And the estimate says what share of the usage it leaves out

    # Upstream #23411: skipped-record warnings repeated once per differing count, and equal counts
    # from different sources were merged into one.
    @shared @priority-low
    Scenario: Skipped session records are reported once, with the total
      Given "laptop" skipped 1 unreadable Codex record and "server" skipped 11
      When the user views usage for all environments
      Then usage gives one notice of 12 skipped records
      And a source reported by two connections is counted once
      When the user views cost for the past 7 days
      Then no share of usage left out is given

    @shared
    Scenario: Usage that could not be read can be read again
      Given the MC cannot read usage
      When the user views cost for the past 7 days
      Then usage says "This environment could not report usage."
      When the MC can read usage again
      And the user refreshes usage
      Then the usage of this environment is shown

    @shared
    Scenario: Refreshing usage fetches prices and reads it again
      Given the user views cost for the past 7 days
      When the user refreshes usage
      Then the MC is asked for the latest model prices
      And usage is read again

    @shared
    Scenario: Usage of one environment leaves the others out
      Given "laptop" is still scanning and "server" has finished
      When the user views usage for "server"
      Then the usage of "server" is shown
      And the usage of this environment is not counted

    # Upstream #16970: the filter removes a provider before totals are made, not only its rows.
    @backlog-desktop @backlog-mobile @shared
    Scenario: Usage can be narrowed to the providers the user picks
      Given usage has Codex and Claude sessions
      When the user filters usage to Claude only
      Then the totals, sessions, shares, chart, tables and limits count Claude alone
      And the shares are worked out again among what is shown
      And the choice is kept after usage is opened again

    @backlog-desktop @backlog-mobile @shared @priority-low
    Scenario: A provider that appears after the user filtered usage is shown
      Given the user hid Codex from usage
      When OpenCode reports usage for the first time
      Then OpenCode is shown alongside the other providers the user did not hide

    # Upstream #17147: Cursor's account history took up to half a minute to read every time.
    @backlog @mc @priority-low
    Scenario: Cursor usage is answered from what was last read while it is read again
      Given Cursor's account usage was read before, even before the MC restarted
      When the user views usage
      Then usage answers at once with the Cursor figures last read, marked as refreshing
      And the fresh Cursor figures follow when they have been read

    @backlog-desktop @backlog-mobile @shared @priority-low
    Scenario: Only the figures still being read are dimmed
      Given Cursor's usage is refreshing and the other providers have answered
      When the user views usage
      Then Cursor's row, its models and the totals are dimmed
      And the other providers' rows are not
      But a hidden provider that is refreshing dims nothing

    @backlog-desktop @backlog-mobile @shared @priority-low
    Scenario: Switching the period keeps the previous one on screen until the new one answers
      Given the user views cost for the past 7 days
      When the user switches to the past 30 days
      Then the past 7 days stay on screen, dimmed and labelled as the past 7 days
      And the past 30 days replace them when they answer

    # The web's breakdown and environment choices the desktop's Usage page does not draw yet.
    @desktop @backlog-desktop
    Scenario: Usage breaks cost down by model and by day
      Given the user views cost for the past 7 days
      When the user breaks usage down by model
      Then each model lists its tokens and estimated cost, largest first
      When the user breaks usage down by day
      Then each day lists its tokens and estimated cost

    # One line per provider, each measured from zero, as the web's UsageProviderChart. Drawing
    # them and following the pointer are UsageChart.qml's own.
    @desktop
    Scenario: The usage chart draws each provider and reads out a day on hover
      Given Codex and Claude both have usage in the past 7 days
      When the user views cost for the past 7 days
      Then the chart draws Codex and Claude over all 7 days
      When the user hovers a day
      Then that day's cost for each provider is read out

    # "laptop" still shows its last answer, asked over a window ten minutes older.
    @desktop
    Scenario: A refresh still under way keeps every provider on the chart
      Given Codex and Claude both have usage in the past 24 hours
      And the user views cost for the past 24 hours
      When 10 minutes pass and "laptop" is slow to answer
      And the user refreshes usage
      Then the chart still draws Codex and Claude

    @desktop
    Scenario: An hour the clocks repeat says which of the two it is
      Given the user is in "America/New_York" on the night its clocks fall back
      When the user views cost for the past 24 hours
      Then the chart tells the two hours labelled 1 AM apart

    # Upstream #15575: the past 24 hours' hour labels ignored the Time format setting.
    @backlog @desktop @priority-low
    Scenario Outline: Hours in the past 24 hours follow the time format
      Given the user set the time format to "<format>"
      When the user views cost for the past 24 hours
      Then midnight on the chart, in its hover and in the hourly table reads "<midnight>"

      Examples:
        | format  | midnight |
        | 24-hour | 00:00    |
        | 12-hour | 12 AM    |

    @desktop
    Scenario: Each model shows its share of the cost
      Given Codex and Claude both have usage in the past 7 days
      When the user views cost for the past 7 days
      Then each model shows what percentage of the total cost it makes up

    # Legacy: packages/shared/src/usageFormat.ts (formatTokens, formatPercent, formatDayShort)
    @backlog @desktop @priority-low
    Scenario Outline: Usage figures are written short enough to line up in a column
      Given a model used <tokens> tokens on "2026-08-07" and makes up a share of 0.123 of the cost
      When the user views usage broken down by model and by day
      Then the tokens read "<shown>"
      And the day reads "Aug 7"
      And the share reads "12.3%"

      Examples:
        | tokens         | shown  |
        | 804            | 804    |
        | 804,000        | 804K   |
        | 76,700,000     | 76.7M  |
        | 19,900,000,000 | 19.9B  |
        | 1,000,000      | 1M     |

      # Upstream #35634: token counts just below a unit boundary move up to the next unit instead of formatting as 1000K.
      Examples:
        | tokens      | shown |
        | 999,999     | 1M    |
        | 999,999,999 | 1B    |
        | -999,999    | -1M   |

    # Upstream #37238: the chart said only its title to a screen reader, and shares showed only under the pointer.
    @backlog @desktop @priority-low
    Scenario: The usage chart and its breakdown bar can be read with a screen reader
      Given usage is shown by provider for the last 30 days
      When a screen reader reads the page
      Then it reads each day's amount for each provider, and the day's total when there are several
      And it reads each part of the cost by type with its amount and its share, once each

    # Upstream #37241: all the totals of the page were read as one run of text.
    @backlog @desktop @priority-low
    Scenario: A screen reader moves through the usage totals one figure at a time
      Given usage for the last 30 days is shown
      When a screen reader moves through the totals, on the page and in a model's own figures
      Then each figure is read with its own label, such as "Cached input, 1M"

    @desktop @backlog-desktop
    Scenario: The user chooses several environments to add up
      Given "laptop", "server" and this environment have usage
      When the user chooses "laptop" and "server" only
      Then usage adds up "laptop" and "server"
      And the usage of this environment is not counted

    # Upstream #33993: opening the Usage page or switching periods blocked on a full transcript scan before showing any totals.
    @mc @shared @backlog-desktop @backlog-mobile
    Scenario: The Usage page shows cached figures immediately while refreshing exact totals
      Given the MC has a completed usage scan saved from earlier
      When the user opens the Usage page or switches the time period
      Then the saved cost and token totals appear immediately while sources are marked refreshing
      And the figures update to exact totals once the background scan finishes

  Rule: Limits

    @mc
    Scenario: Provider limits are checked when a client asks for providers again
      When a client refreshes providers
      Then the MC checks Codex and Claude rate limits

    @mc
    Scenario: A failed limit check keeps the last known limits
      Given Codex limits were read an hour ago
      When the next limit check fails
      Then the last known Codex limits remain

    @mc
    Scenario: An API key account has no limits to show
      Given Claude is signed in with an API key
      Then Claude limits are reported as unsupported

    @mc
    Scenario Outline: Using a banked Codex reset credit
      Given a Codex account <credits>
      When the user uses a reset credit
      Then the user is told "<message>"

      Examples:
        | credits                              | message                                |
        | with one banked reset credit         | Reset applied. Your windows have cleared. |
        | with no reset credits left           | No reset credit left.                  |
        | whose credit another device redeemed | That credit was already redeemed.      |

    @shared
    Scenario: Limits are pooled per provider with one share per account
      Given two Codex accounts
      When the user views limits
      Then Codex shows one 5-hour number made up of both accounts
      And the account that resets soonest comes first

    # Upstream #20349: accounts out of weekly allowance add no usable session quota to the pool.
    @shared @backlog-desktop @backlog-mobile
    Scenario: An account that spent its weekly allowance adds no session quota to the pool
      Given two Codex accounts with all their 5-hour quota left
      And one of them has spent its whole weekly allowance
      When the user views limits
      Then Codex's 5-hour number counts only the other account's quota
      And the spent account's session quota is expected back no sooner than its weekly reset

    @desktop @backlog-desktop
    Scenario: Each account in Limits is told apart by its chip
      Given two Codex accounts
      When the user views limits
      Then each account shows its initials in a colour of its own, the same on every visit
      And an account signed in on a provider instance shows that instance's badge instead

    # Upstream #24940: the ChatGPT usage card never said which connected accounts it covered.
    @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario: The ChatGPT usage card names the connected accounts it covers
      Given two Codex instances "Work" and "Personal" connected with ChatGPT on "studio"
      When the user views limits
      Then the ChatGPT usage card lists "Work on studio" and "Personal on studio"

    # Upstream #24630: limit bars took the provider's colour even when the account had an accent of
    # its own, in Limits and in the limits shown above the composer.
    @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario Outline: An account's limits are drawn in the account's accent colour
      Given two Claude accounts, one with a blue accent and one with no accent
      When the user views <where>
      Then the blue account's limits are drawn in blue
      And the other account's limits are drawn in Claude's colour

      Examples:
        | where                            |
        | limits                           |
        | the limits shown above the composer |

    # Upstream #24630: the low-allowance warning colours win over the account's accent.
    @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario: A nearly spent limit above the composer warns in place of the account colour
      Given a Claude account with a blue accent that has 10% of its 5-hour allowance left
      When the user views the limits shown above the composer
      Then that limit is drawn in the warning colour, not blue

    # Upstream #25214: a pooled limit could show an older plan beside fresh quota, depending on the
    # order environments answered.
    @shared @backlog-desktop @backlog-mobile
    Scenario: A pooled limit names the plan its freshest report gives
      Given "laptop" last reported the Claude account on the Team plan an hour ago
      And "server" reported the same account on the Max plan a minute ago
      When the user views limits for all environments
      Then the Claude limit names the Max plan

    @shared
    Scenario: Opening limits checks them at most every five minutes
      Given limits were checked two minutes ago
      When the user opens limits
      Then the limits are not checked again

    @shared
    Scenario: Refreshing limits checks them even within five minutes
      Given limits were checked two minutes ago
      When the user opens limits
      And the user refreshes usage
      Then the limits are checked again

    @shared
    Scenario: A provider whose limits could not be read is named
      Given Codex could not read its limits
      When the user views limits
      Then usage says "Codex: Could not read limits."

    # Upstream #17055: a Codex that needs signing in lost its "codex login" guidance and said
    # only that limits could not be read.
    @mc @shared @backlog-desktop @backlog-mobile
    Scenario: Limits of a Codex that needs signing in say how to sign in
      Given Codex is not signed in
      When the user views limits
      Then the Codex limit says to sign in with "codex login"
      And it does not say "Could not read limits."

    @desktop
    Scenario: Without limits to show the page says what will show there, and when
      Given no provider reports limits
      When the user views limits
      Then the usage page says "Limits show here once a provider reports them."

    # Limits are what is left now, so a window would change nothing there.
    @desktop
    Scenario: Limits offer no window to pick
      Given the user views cost for the past 30 days
      When the user views limits
      Then the usage page offers no window
      When the user views cost for the past 30 days
      Then the usage page offers the past 30 days, chosen

    @shared
    Scenario: Without limits to show the page says so
      Given no provider reports limits
      When the user views limits
      Then usage says "No provider on the selected environments reports subscription limits."

    # Upstream #22936: an environment switched off in Connections kept its last limits on screen.
    @shared @backlog-desktop @backlog-mobile
    Scenario: Limits leave out an environment that is switched off
      Given the environments "laptop" and "server" each report Codex limits
      When the user switches "server" off in Connections
      Then limits show only the Codex limits of "laptop"
      When the user switches "server" back on
      Then limits show the Codex limits of both again

    @shared
    Scenario: Leaving usage stops following limits
      Given the user views limits
      When the user leaves usage
      Then limits are no longer followed

    # Grok, Cursor and OpenCode Go limits, and the /usage-limits composer command, are in
    # providers/usage-limits.feature.

    @shared
    Scenario: A banked reset credit is spent once the user confirms
      Given Codex has a reset credit banked
      When the user views limits
      Then limits show 1 reset credit banked for Codex
      When the user uses the reset credit and confirms
      Then the user is told "Reset applied. Your windows have cleared."
      And the credit is spent on the Codex instance
      And limits show 0 reset credits banked for Codex

    # The confirmation is UsagePage.qml's own dialog (tst_UsagePage.qml); the desktop's
    # feature runner doesn't drive it yet.
    @shared @backlog-desktop
    Scenario: The user backs out of spending a reset credit
      Given Codex has a reset credit banked
      When the user starts to use the reset credit but cancels
      Then the credit is still banked

    # A tablet shows the desktop's layout, whose Usage page asks under the phone's Back.
    @mobile
    Scenario: Back closes the reset question on a tablet
      Given Codex has a reset credit banked
      When the user starts to use the reset credit on a tablet and presses Back
      Then the credit is still banked

    @shared
    Scenario Outline: A reset credit that cannot be used says why
      Given Codex has a reset credit banked
      And <situation>
      When the user uses the reset credit and confirms
      Then the user is told "<message>"

      Examples:
        | situation                                 | message                           |
        | no rate-limit window is in use            | Nothing to reset right now.       |
        | the account has no credit left            | No reset credit left.             |
        | the credit was redeemed on another device | That credit was already redeemed. |

    @backlog @desktop
    Scenario Outline: A limit says whether usage is keeping up with its window
      Given a limit window that is <elapsed> through its period with <used> used
      When the user views limits
      Then the limit says usage is <pace>

      Examples:
        | elapsed | used | pace                                                  |
        | 20%     | 60%  | ahead of pace: spending faster than the window elapses |
        | 50%     | 50%  | on pace with the window                               |
        | 80%     | 30%  | under pace: headroom left for the rest of the window  |

    # Upstream #14477: pooled Limits bars lacked the even-pace mark single-account bars have.
    @backlog-desktop @backlog-mobile @shared @priority-low
    Scenario: A pooled limit marks where each account would be at an even pace
      Given two Codex accounts whose 5-hour windows are 25% and 75% through
      When the user views limits
      Then Codex's pooled limit marks where each account's usage would be at an even pace
      And each account's pace is also said in words
      But an account whose window timing is unknown gets no mark

    @backlog @desktop
    Scenario: A limit says when it resets
      Given a limit window that resets in 3 hours
      When the user views limits
      Then the limit shows the time it resets and how long that is from now

    # Upstream #17869. Under a minute is not yet reset, so it never reads "resets in 0m".
    @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario Outline: How long until a limit resets is worded for the time left
      Given a limit window that resets in <time left>
      When the user views limits
      Then the limit says "<wording>"

      Examples:
        | time left     | wording            |
        | 2 hours       | resets in 2h 0m    |
        | 1 minute      | resets in 1m       |
        | 45 seconds    | resets momentarily |
        | 1 second      | resets momentarily |
        | 0 seconds     | resets now         |

    @backlog @desktop @priority-low
    Scenario: An account's email can be revealed and hidden
      Given the limits show a provider account whose email is masked
      When the user reveals the email
      Then the full email is shown
      When the user hides it again
      Then the email is masked

  Rule: Keyboard shortcuts on the Usage page

    # Upstream #10158. Letter shortcuts stay out of text fields, popups and dialogs.
    @desktop @backlog @priority-low
    Scenario Outline: A letter key shows that usage metric
      Given the user is on the Usage page
      When the user presses "<key>"
      Then the Usage page shows the <metric> metric

      Examples:
        | key | metric |
        | C   | cost   |
        | T   | tokens |
        | L   | limits |

    @desktop @backlog @priority-low
    Scenario Outline: Ctrl or Cmd with Shift and a number picks the usage period
      Given the user is on the Usage page showing cost
      When the user presses <shortcut>
      Then usage covers the past <window>

      Examples:
        | shortcut     | window   |
        | Ctrl+Shift+1 | 24 hours |
        | Ctrl+Shift+2 | 7 days   |
        | Ctrl+Shift+3 | 30 days  |
        | Ctrl+Shift+4 | 90 days  |

    @desktop @backlog @priority-low
    Scenario: The usage period shortcuts do nothing while limits is shown
      Given the user is on the Usage page showing limits
      When the user presses Ctrl+Shift+2
      Then the Usage page still shows limits

    @desktop @backlog @priority-low
    Scenario: Escape goes back from the Usage page to the page before it
      Given the user opened usage from a thread
      When the user presses Escape
      Then the thread is shown again

    @desktop @backlog @priority-low
    Scenario: Escape in a text field on the Usage page does not leave the page
      Given the user is typing in a text field on the Usage page
      When the user presses Escape
      Then the Usage page stays open

    @desktop @backlog @priority-low
    Scenario: A letter typed in a text field on the Usage page does not change the metric
      Given the user is typing in a text field on the Usage page showing cost
      When the user types "t"
      Then the Usage page still shows cost

  # The MC's half passes: "The summary splits each cost by speed and token type" above.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Cost breaks down by token type and speed
    Given Claude ran at standard and Fast speed, Codex at standard, and "server" does not split its costs
    When the user opens the Usage tab
    Then cost is split by token type, and by speed when Fast or Ultrafast was used
    And what is only known as a total is named as not split, and the parts add up to the total

  @shared @backlog-desktop @backlog-mobile
  Scenario: Cost breaks down by model
    Given a model with priced usage on two days, and one without a known price
    When the user opens the Usage tab
    Then opening a model shows its cost, tokens, cost per million tokens, cache hit rate and trend
    And what is not counted by token type or speed is named, not estimated
    And an unpriced model offers Set price
