# Sources:
#   https://github.com/pingdotgg/t3code/pull/39435
#   https://github.com/pingdotgg/t3code/pull/28111
#   https://github.com/pingdotgg/t3code/pull/38158
#   https://github.com/pingdotgg/t3code/pull/38567
#   https://github.com/pingdotgg/t3code/pull/32219
#   https://github.com/pingdotgg/t3code/pull/25711
#   https://github.com/pingdotgg/t3code/pull/36367
#   https://github.com/pingdotgg/t3code/pull/36727
#   https://github.com/pingdotgg/t3code/pull/33725
#   https://github.com/pingdotgg/t3code/pull/30565
#   https://github.com/pingdotgg/t3code/pull/30694
#   https://github.com/pingdotgg/t3code/pull/30859
#   https://github.com/pingdotgg/t3code/pull/30683
#   https://github.com/pingdotgg/t3code/pull/29415
#   https://github.com/pingdotgg/t3code/pull/24139
#   https://github.com/pingdotgg/t3code/pull/15632
#   https://github.com/pingdotgg/t3code/pull/25453
#   https://github.com/pingdotgg/t3code/pull/25220
#   https://github.com/pingdotgg/t3code/pull/23729
#   https://github.com/pingdotgg/t3code/pull/21899
#   https://github.com/pingdotgg/t3code/pull/21898
#   https://github.com/pingdotgg/t3code/pull/17769
#   https://github.com/pingdotgg/t3code/pull/21862
#   https://github.com/pingdotgg/t3code/pull/21863
#   https://github.com/pingdotgg/t3code/pull/15661
#   https://github.com/pingdotgg/t3code/pull/17848
#   https://github.com/pingdotgg/t3code/pull/10409
#   https://github.com/pingdotgg/t3code/pull/13650
#   https://github.com/pingdotgg/t3code/pull/13599
#   https://github.com/pingdotgg/t3code/pull/13731 (Cursor tier and speed suffixes priced by base model)
#   docs/user/usage.md (Understand your usage, Set custom model prices)
#   apps/server-ex/lib/hal_c2/usage.ex (server.getUsageSummary, server.refreshUsageRates, windows, fingerprints, 90-day cache)
#   apps/server-ex/lib/hal_c2/usage/transcripts.ex (Claude, Codex and Grok Build transcripts)
#   apps/server-ex/lib/hal_c2/usage/pricing.ex (rate table, daily TTL, snapshot fallback, usagePriceOverrides, cost sources)
#   apps/server-ex/lib/hal_c2/usage/aggregator.ex
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (HalC2.Plugins.UsageSource: plugin sources shown beside the totals)
#   plugins/cliproxyapi/mc/cliproxyapi.ex (the CLIProxyAPI usage source)
#   apps/web/src/routes/usage.tsx, apps/web/src/components/usage/ (environment filter, model prices dialog)
#   packages/contracts/src/usage.ts (UsageSummary, UsageReadError, cost sources)
#   apps/server/src/usage/usagePricing.ts (bare family names unpriced, bracket suffix stripped)
#   apps/server/src/usage/usageTranscripts.ts (Codex token_count dedupe, fork-copy suppression)
#   apps/server/src/usage/UsageLimitSources.ts (provider with no history folder)
#   apps/server/src/provider/CodexTurnTokenUsage.ts, apps/server/src/provider/ClaudeTurnTokenUsage.ts (per-turn usage records)
#   apps/server/src/usage/usageScanCache.ts, usageTranscriptReader.ts, UsageService.ts (resume guard, tail lines, saved scan, shared scans, price floor)
#   https://github.com/pingdotgg/t3code/pull/15101
#   https://github.com/pingdotgg/t3code/pull/15333
#   https://github.com/pingdotgg/t3code/pull/23963
#   https://github.com/pingdotgg/t3code/pull/11391
#   https://github.com/pingdotgg/t3code/pull/22392
#   https://github.com/pingdotgg/t3code/pull/30690
#   https://github.com/pingdotgg/t3code/pull/28004
#   https://github.com/pingdotgg/t3code/pull/28952
#   https://github.com/pingdotgg/t3code/pull/13809
#   https://github.com/pingdotgg/t3code/pull/33661
#   https://github.com/pingdotgg/t3code/pull/33721
#   https://github.com/pingdotgg/t3code/pull/20276
#   https://github.com/pingdotgg/t3code/pull/25430
#   https://github.com/pingdotgg/t3code/pull/35179
#   https://github.com/pingdotgg/t3code/pull/35423
#   https://github.com/pingdotgg/t3code/pull/35497
#   https://github.com/pingdotgg/t3code/pull/36237
#   https://github.com/pingdotgg/t3code/pull/24319

Feature: Usage
  Usage adds up token use and estimated API-equivalent cost from the provider CLIs' own
  session history, so work done outside HAL-C2 counts too. Each provider plugin that
  keeps transcripts contributes them; the MC prices them and the clients combine
  environments.

  Background:
    Given a connected environment with Codex, Claude and Grok history

  @mc
  Scenario: Usage totals tokens and cost per day, provider and model
    When the user opens Usage for the last seven days
    Then tokens, cache savings and estimated cost are shown per day, provider and model

  @mc
  Scenario: Usage can be read per hour for up to a day
    When the user asks for hourly usage over the last twelve hours
    Then usage is shown per hour

  @mc
  Scenario Outline: A usage window that cannot be read is refused
    When the user asks for usage <window>
    Then the request is refused with "<detail>"

    Examples:
      | window                                  | detail                                                                   |
      | from 2026-09-10 until 2026-09-01        | sinceDay '2026-09-10' is after untilDay '2026-09-01'                     |
      | from "yesterday"                        | sinceDay 'yesterday' is not a valid date                                 |
      | per hour over two days                  | Hourly usage window must be greater than zero and at most 24 hours       |
      | per hour without start and end instants | Hourly usage requires valid sinceTime and untilTime instants            |
      | without a time zone                     | sinceDay, untilDay, and timeZone are required                            |

  @mc
  Scenario: Work done in the CLI outside HAL-C2 is counted
    Given the user ran Claude Code directly in a terminal yesterday
    When the user opens Usage
    Then yesterday's Claude usage includes that session

  @mc
  Scenario: Grok turns without a completed-turn record are not counted
    Given a Grok session whose last turn never completed
    When the user opens Usage
    Then that turn is missing from the totals

  # Upstream #21863: Codex per-request and cumulative token counters are reconciled in usage totals.
  @mc @plugin-codex
  Scenario: Codex tokens are counted once when it reports both per-request and running totals
    Given a Codex turn reported 3 requests of 1000 tokens each and a running total of 3000 tokens
    When the user opens usage
    Then the turn counts 3000 tokens

  # Upstream #29415: a Codex request finished in a turn that was then interrupted is written only as
  # its own record, and the next turn's running total was dropped as inconsistent with it.
  @mc @plugin-codex
  Scenario: Codex requests of an interrupted turn are counted
    Given a Codex turn was interrupted after a request of 390 tokens finished
    And the next turn used 120 tokens, its running total counting both
    When the user opens Usage
    Then Codex counts 510 tokens
    And Usage reports no malformed records

  # Upstream #23729: a forked or subagent Codex transcript starts with totals it inherited, and
  # its first request was dropped as a skipped record.
  @mc @plugin-codex @priority-low
  Scenario: The first request of a forked Codex transcript is counted
    Given a Codex subagent's transcript starts with its parent's running total of 5000 tokens
    And its first request used 800 tokens
    When the user opens Usage
    Then that request counts 800 tokens
    And the inherited 5000 tokens are not counted again

  @mc
  Scenario: A cost reported by the provider is used as is
    Given a Grok turn that reported its own cost
    When the user opens Usage
    Then that turn's cost is the provider's reported cost

  @mc
  Scenario: Models without a known price are marked unpriced
    Given a turn on a model missing from the price table
    When the user opens Usage
    Then that model's cost is marked unpriced

  @mc
  Scenario: A bare model family name is marked unpriced rather than guessed
    Given a turn recorded only the model family name "opus"
    When the user opens Usage
    Then that model is marked unpriced rather than priced at one generation's rate

  # Upstream #28004: a reseller listing a bare model name at a markup left the name unpriced.
  @mc
  Scenario: A bare model name is priced at its maker's rate when a reseller marks it up
    Given the price table lists "gemini-4-argon" from Google and at 2.7 times that from a reseller
    And a turn recorded the model "gemini-4-argon"
    When the user opens Usage
    Then that model is priced at Google's rate

  # Upstream #28004: if the model makers' own entries disagree with each other, the bare name
  # stays unpriced.
  @mc @priority-low
  Scenario: A bare model name stays unpriced when its makers disagree
    Given the price table lists "orbit-1" from two model makers at different prices
    And a turn recorded the model "orbit-1"
    When the user opens Usage
    Then that model's cost is marked unpriced

  @mc
  Scenario: A model's larger context variant is priced at its base rate
    Given a turn on a model recorded with a bracketed context-size suffix such as "[1m]"
    When the user opens Usage
    Then that model is priced at the rate of its base model

  # Upstream #13731: Cursor names carry tier and speed suffixes that the price table does not key on.
  @backlog @mc @plugin-cursor @priority-low
  Scenario: A Cursor model with a tier or speed suffix is priced at its base model's rate
    Given a Cursor turn on a model whose name carries a tier or speed suffix
    When the user opens Usage
    Then the turn's cost and cache savings use the rate of its base model

  @backlog @mc @plugin-cursor @priority-low
  Scenario: A Cursor turn's reported cost is kept when its model is a tier or speed variant
    Given Cursor reported a cost for a turn on a model whose name carries a tier or speed suffix
    When the user opens Usage
    Then that turn's cost is the reported cost

  @mc
  Scenario: Usage uses a saved copy of prices when the price table cannot be fetched
    Given the MC fetched the price table before
    And the price table cannot be fetched now
    When the user opens Usage
    Then costs use the saved price table

  @mc
  Scenario: Without any price table every model is unpriced
    Given the MC has never fetched the price table and cannot fetch it now
    When the user opens Usage
    Then every model is marked unpriced

  @mc
  Scenario: Refreshing fetches new prices ahead of the daily refresh
    Given a new model appeared with no cost
    When the user refreshes Usage
    Then the price table is fetched again
    And the new model is priced when the table knows it

  @mc
  Scenario: A custom model price replaces automatic pricing
    Given the user saved a custom price for "my-model" of 1 USD input and 2 USD output per million tokens
    When the user opens Usage
    Then "my-model" is priced with the custom rates
    And a provider-reported cost for "my-model" is replaced by the custom price

  @mc
  Scenario: Blank cache rates use the input rate
    Given the user saved a custom price for "my-model" without cache rates
    When the user opens Usage
    Then cache reads and writes of "my-model" are priced at its input rate

  @mc
  Scenario: Resetting a custom price returns the model to automatic pricing
    Given the user saved a custom price for "claude-sonnet"
    When the user resets "claude-sonnet" to automatic
    Then "claude-sonnet" is priced from the price table again

  @mc
  Scenario: Each account's history counts, including disabled accounts
    Given two Claude accounts with their own homes, one of them disabled
    When the user opens Usage
    Then both accounts' history is counted

  @mc
  Scenario: A home set through the account's environment is followed
    Given a Codex account whose CODEX_HOME points at "~/work-codex"
    When the user opens Usage
    Then history under "~/work-codex" is counted

  @mc
  Scenario: A history directory shared by two accounts counts once
    Given two accounts that read the same history directory
    When the user opens Usage
    Then that history is counted once

  @mc
  Scenario: A history directory seen by two environments counts once
    Given two environments on the same machine that read the same history directory
    When the user opens Usage with both environments selected
    Then that history is counted once

  # Upstream #25220: a recreated container gets a new hostname, so kept history looked like another machine's.
  @mc @priority-low
  Scenario: History kept across a recreated container still counts once
    Given the MC runs in a container whose HAL-C2 home is kept on a volume
    When the container is recreated with a new hostname
    Then the kept provider history keeps this machine's identity and is counted once
    And an operator-set host id overrides the saved one

  @mc
  Scenario: A repeat scan reads only what changed
    Given the user opened Usage a minute ago
    And one transcript grew since
    When the user opens Usage again
    Then only the new lines of that transcript are read

  @mc @priority-low
  Scenario: Codex repeating an unchanged token count is counted once
    Given a Codex session re-sends the same token count at a stream boundary
    When the user opens Usage
    Then the repeated count adds nothing to the totals

  # Upstream #22392: Codex re-sending the first count of its sequence billed that request twice.
  @mc @plugin-codex @priority-low
  Scenario: Codex re-sending its first token count of a run is counted once
    Given a Codex session reported a request of 120 tokens and then a running total of 240 tokens
    When it re-sends its first count and then reports a running total of 360 tokens
    Then the session counts 360 tokens
    And no record is skipped

  @mc @priority-low
  Scenario: A transcript record too large to hold in memory still counts its usage
    Given a Codex transcript holds a tool output of several hundred megabytes that records 10,000 tokens
    And a Claude transcript records 2,000 tokens
    When the user opens Usage
    Then the usage counts all 12,000 tokens

  # Legacy: apps/server/src/usage/usageTranscriptReader.ts (tailRecords), usageScanCache.ts
  @mc
  Scenario: A transcript line the CLI is still writing is counted once it is complete
    Given a transcript whose last line has no line ending yet
    When the user opens Usage
    Then that unfinished line is counted in the totals
    When the CLI finishes the line and the user opens Usage again
    Then the line is counted once

  # Legacy: apps/server/src/usage/usageTranscriptReader.ts (guard hash, shrunk file)
  @mc
  Scenario Outline: A transcript that did not just grow is read again from the start
    Given the user opened Usage and a transcript was read
    And the transcript was then <change>
    When the user opens Usage again
    Then the whole transcript is read again
    And its earlier lines are not counted twice

    Examples:
      | change                                                  |
      | rewritten with different text but the same start        |
      | replaced by a shorter file                              |

  # Legacy: apps/server/src/usage/usageScanCache.ts (decodeScanCache, cache version, corrupt rows)
  @mc
  Scenario Outline: A saved scan the MC cannot trust is discarded
    Given the MC saved its scan of the history before it restarted
    And the saved scan <damage>
    When the user opens Usage
    Then the affected transcripts are read from the start
    And the usage page is still shown

    Examples:
      | damage                                         |
      | was written by an older version of the MC      |
      | is not readable                                |
      | has one entry that is damaged                  |
      | has one entry whose records are damaged        |

  # Release downgrades (OTP release_handler): each scan cache version keeps a file of its
  # own, so a rolled-back MC reads its own intact cache.
  @mc
  Scenario: A newer MC leaves an older MC's saved scan as it was
    Given an older MC saved its scan of the history
    And the CLI has since deleted a transcript the older MC counted
    When the user opens Usage
    Then the deleted transcript still counts
    And the older MC's saved scan is unchanged, for an MC rolled back to read

  # Legacy: apps/server/src/usage/UsageService.ts (in-flight scans keyed by request and prices)
  @mc @priority-low
  Scenario: Identical requests that overlap share one scan
    Given the user opened Usage in two clients at the same moment
    When both ask for the same window and time zone
    Then the transcripts are scanned once and both get the same totals

  # Legacy: apps/server/src/usage/UsageService.ts ("does not share an in-flight scan after custom prices change")
  @mc @priority-low
  Scenario: A scan under way does not answer a request made after a price changed
    Given a usage scan is under way
    When the user saves a custom price and asks for usage
    Then the new request gets totals priced with the new price

  # Legacy: apps/server/src/usage/UsageService.ts ("does not orphan an in-flight scan when its first caller is interrupted")
  @mc @priority-low
  Scenario: A scan other callers wait for survives its first caller leaving
    Given two clients wait on the same usage scan
    When the client that started it disconnects
    Then the other client still receives the totals

  # Legacy: apps/server/src/usage/UsageService.ts (RATES_REFRESH_FLOOR_MS, "refetches a rate table inside its TTL only when the client asks")
  @mc
  Scenario: Refreshing again within a minute does not fetch prices again
    Given the user refreshed Usage and prices were fetched ten seconds ago
    When the user refreshes Usage again
    Then the price table is not fetched again
    And an ordinary open of Usage never fetches inside the daily refresh

  # Legacy: apps/server/src/usage/UsageService.ts (pricing fetched while transcripts stream, 10 s timeout)
  @mc @priority-low
  Scenario: A price table that is slow to fetch does not hold up the scan
    Given the price table has to be fetched and the source is slow
    When the user opens Usage
    Then the transcripts are scanned while the table is fetched
    And a fetch that takes longer than 10 seconds is treated as failed

  # Legacy: apps/server/src/usage/UsageService.ts (collectDirs: MTIME_SLACK_MS)
  @mc
  Scenario: Only transcripts touched near the window are read, and only records inside it count
    Given a Claude transcript last changed 30 hours before the window began, holding records from before and inside the window
    And another transcript last changed 40 hours before the window began
    When the user opens Usage for that window
    Then the first transcript is read and only its records inside the window are counted
    And the second transcript is not opened

  # Legacy: apps/server/src/usage/UsageService.ts (codexEventOccurrences)
  @mc
  Scenario: A moved copy of a Codex rollout counts once but equal events inside one rollout all count
    Given a Codex rollout was copied into another folder
    And one rollout has two token counts with identical time, model and totals
    When the user opens Usage
    Then each event of the copied rollout is counted once
    And the two identical events inside a single rollout are both counted

  # Upstream #25453: compressed Codex rollouts were skipped, so those sessions were missing from the totals.
  @mc
  Scenario: A compressed Codex rollout is counted
    Given a Codex rollout saved compressed as ".jsonl.zst"
    When the user opens Usage
    Then its tokens are counted like an uncompressed rollout's

  # Legacy: apps/server/src/usage/usageTranscripts.ts (Grok reads updates.jsonl only)
  @mc
  Scenario: Only Grok's session update log is read as usage
    Given a Grok session folder with "updates.jsonl" and other JSONL files
    When the user opens Usage
    Then only "updates.jsonl" contributes to the totals

  @mc
  Scenario: History cleaned up by the CLI still counts for 90 days
    Given a transcript that was counted last week and has since been deleted by the CLI
    When the user opens Usage
    Then last week's totals still include it

  # Upstream #28111: how long the usage history is kept can be set, past the 30 days the Claude CLI keeps its own.
  @mc @backlog @priority-low
  Scenario Outline: The operator chooses how long usage history is kept
    Given the environment's settings keep usage history for <kept>
    And a transcript counted <age> ago has since been deleted by the CLI
    When the usage of that day is asked for
    Then that transcript <counted>

    Examples:
      | kept          | age      | counted           |
      | 365 days      | 200 days | still counts      |
      | unlimited     | 3 years  | still counts      |
      | 30 days       | 60 days  | no longer counts  |

  # Upstream #28111: nothing is deleted while the settings cannot be read or have just been widened.
  @mc @backlog @priority-low
  Scenario Outline: Usage history is not deleted on a setting the MC cannot rely on
    Given the MC keeps a year of usage history
    When <happens>
    Then the history already kept is still there

    Examples:
      | happens                                                                        |
      | the settings file cannot be read                                               |
      | a scan begun under a shorter setting ends after the user chose a longer one    |

  # Upstream #13599: Claude's fast mode bills at a multiple of the standard rate.
  @mc @plugin-claude @priority-low
  Scenario: A Claude request in fast mode is priced at the fast rate
    Given a Claude request on Opus 5.5 in fast mode that costs $0.28 at the standard rate
    When the user opens Usage
    Then the request is priced at $0.56

  # Upstream #24139: Claude's advisor calls appear only inside the executor's usage, so Usage
  # showed the executor's $0.13 and dropped the advisor's $0.75.
  @mc @plugin-claude
  Scenario: A Claude advisor call counts under the advisor's model
    Given a Claude turn whose executor consulted an advisor on another model
    When the user opens Usage
    Then the advisor's tokens are counted and priced under the advisor's model
    And the executor's request is counted once, as before
    And transcripts counted before this are read again to pick up their advisor calls

  # Upstream #21898: Codex can omit its first turn's tier, which priced it at Standard.
  # Upstream #21899: same change as #21898.
  @mc @plugin-codex @priority-low
  Scenario: A Codex turn started on Fast is priced at Fast when Codex did not record the tier
    Given a Codex thread was started on the Fast service tier
    And Codex's transcript does not record a tier for that turn
    When the user opens Usage
    Then that turn is priced at the Fast rate
    And a tier Codex did record wins over the one the thread asked for

  # Upstream #10409: Cursor's account history counts only once the user has enabled it.
  @mc @plugin-cursor @backlog @priority-low
  Scenario: Cursor's account history is not counted until the user enables Cursor account usage
    Given Cursor is signed in and the user has not enabled Cursor account usage
    When the user opens Usage
    Then Cursor's history is not counted

  @mc @plugin-opencode @backlog @priority-low
  Scenario: OpenCode's local history counts toward usage
    Given OpenCode has local session history
    When the user opens Usage
    Then OpenCode's tokens are counted

  @mc @plugin-antigravity @backlog @priority-low
  Scenario: Antigravity's local history counts toward usage
    Given Antigravity has local session history
    When the user opens Usage
    Then Antigravity's tokens are counted

  # Upstream #39435: Antigravity's own index of conversations was read as a broken conversation.
  @mc @plugin-antigravity @backlog @priority-low
  Scenario Outline: Antigravity's history is called incomplete only when a conversation cannot be read
    Given Antigravity's history holds <file> beside its conversations
    When the user opens Usage
    Then Antigravity's usage is <shown>

    Examples:
      | file                                  | shown                                            |
      | its index of conversation summaries   | shown with no warning                            |
      | a conversation that cannot be read    | shown with a warning that some could not be read |

  # Upstream #17769: usage reads each Antigravity instance's own data directory.
  @mc @plugin-antigravity @backlog @priority-low
  Scenario: An Antigravity instance with its own data directory counts toward usage
    Given an Antigravity instance whose environment sets its own data directory
    And that directory holds local session history
    When the user opens Usage
    Then that instance's tokens are counted
    And history shared with the default instance is counted once

  @mc
  Scenario: A scan that fails is reported
    Given the transcripts cannot be scanned
    When the user opens Usage
    Then the user is told "Transcripts could not be scanned."

  # Upstream #15661: unreadable files used to drop their usage while the source said ok.
  @mc
  Scenario: A scan that could not read every transcript says its usage is incomplete
    Given one Claude transcript cannot be read and the others can
    When the user opens Usage
    Then Claude's usage is marked incomplete, saying how many transcripts could not be read
    And it counts the readable transcripts and the usage saved from the unreadable one
    And a later scan that reads everything is no longer marked incomplete

  # Upstream #21862: records a reader skipped inside a readable transcript went unreported, and
  # the next incremental scan forgot them.
  @mc @priority-low
  Scenario: Records a scan skipped keep the usage marked incomplete
    Given a Claude transcript can be read but some of its records could not be understood
    When the user opens Usage
    Then Claude's usage is marked incomplete
    And it stays marked incomplete after a later scan that reads only what was added since

  # Clients leave a missing source out of the totals; saved records keep counting.
  @mc @priority-low
  Scenario: A provider with no history folder on an environment is noted and its saved usage still counts
    Given an environment where Grok has never written a history folder
    And the MC counted Grok usage there before
    When the user opens Usage
    Then the environment says it has no transcript directory for Grok
    And the Grok usage counted before is still in the totals

  @desktop @mobile @backlog-mobile
  Scenario: Usage can be filtered by environment
    Given two connected environments
    When the user selects only one environment in Usage
    Then costs, tokens and limits are shown for that environment only

  # Upstream #28952: totals always counted every model. There is no control; the filter is set in
  # the environment's settings file or sent with the request.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario Outline: Usage totals can be limited to some models
    Given turns on "orbit-1", "orbit-2" and "drift-9" in one environment
    And that environment's settings <filter>
    When the user opens Usage
    Then the totals count only <counted>

    Examples:
      | filter                                    | counted                  |
      | include only "orbit-1" from Claude        | "orbit-1" from Claude    |
      | exclude "drift-9"                         | "orbit-1" and "orbit-2"  |

  # Upstream #28952: a mixed-model session keeps exact totals for the models the filter keeps.
  @mc @priority-low
  Scenario: A session that mixed models keeps exact totals for the models kept
    Given one session ran turns on "orbit-1" and "drift-9"
    And Usage excludes "drift-9"
    When the user opens Usage
    Then the session's "orbit-1" tokens and cost are counted in full
    And none of its "drift-9" tokens are

  @desktop @mobile @backlog-mobile @priority-low
  Scenario: Environments still scanning are shown as they finish
    Given two connected environments, one slow to scan
    When the user opens Usage
    Then the fast environment's results appear first
    And the slow environment is shown as still scanning until it responds

  @desktop
  Scenario: A custom price is saved to several environments at once
    Given two connected environments
    When the user saves a custom price for "my-model" to both
    Then each environment reports that the price saved

  @desktop
  Scenario: An offline environment is marked not saved and can be retried
    Given one of two selected environments is offline
    When the user saves a custom price to both
    Then the offline environment is marked "Not saved"
    When the environment reconnects and the user chooses "Retry failed saves"
    Then the price is saved there without writing again to the other environment

  @desktop
  Scenario: Environments with different prices show the price as mixed
    Given two environments with different prices for "my-model"
    When the user opens Model prices with both selected
    Then the price of "my-model" is shown as "Mixed"

  @desktop
  Scenario: A reset marked for removal can be undone before saving
    Given the user marked "claude-sonnet" to reset to automatic
    When the user undoes the reset before saving
    Then the custom price of "claude-sonnet" is kept

  @tui
  Scenario: The TUI shows usage totals
    When the user opens Usage in the TUI
    Then tokens and estimated cost per provider are shown

  # A usage-source plugin (HalC2.Plugins.UsageSource) whose usage the transcripts already
  # count: the requests an agent sends through CLIProxyAPI are in its own transcript too.
  # The MC side is in plugins/cliproxyapi.feature.
  @desktop @tui @mobile @backlog-mobile @plugin-cliproxyapi
  Scenario: What a proxy handed out shows beside the totals, not in them
    Given a connected environment whose CLIProxyAPI handed out 4 requests
    When the user opens Usage
    Then the proxy's 4 requests show beside the totals, not in them

  # A proxy pooling several accounts says what each used, named as its own page names
  # them (by email), under its line and still outside the totals.
  @desktop @tui @mobile @backlog-mobile @plugin-cliproxyapi
  Scenario: What each account a proxy pools used shows under it
    Given a connected environment whose CLIProxyAPI pooled these accounts:
      | account       | requests | tokens | cost |
      | a@example.com | 3        | 200000 | 1.10 |
      | b@example.com | 1        | 700000 | 2.00 |
    When the user opens Usage
    Then the proxy's accounts show under it, the most used first:
      | account       | requests |
      | b@example.com | 1        |
      | a@example.com | 3        |

  # Per-turn totals of apps/server/src/provider/CodexTurnTokenUsage.ts and ClaudeTurnTokenUsage.ts,
  # recorded on each provider turn (they feed the usage analytics, not the Usage page).
  @mc
  Scenario: A finished turn records how many tokens it used
    Given a Codex turn that read 12000 tokens, 9000 of them cached, and wrote 800
    When the turn completes
    Then the turn is recorded with complete usage of 12000 input and 800 output tokens
    And the cached tokens are not above the input tokens

  @mc
  Scenario Outline: A turn that did not finish records its usage as partial
    Given a <provider> turn that used some tokens
    When the turn ends <ending>
    Then the turn's usage is recorded as partial

    Examples:
      | provider | ending                |
      | Codex    | interrupted by user   |
      | Codex    | with an error         |
      | Claude   | interrupted by user   |
      | Claude   | with an error         |

  @mc
  Scenario Outline: A turn whose provider reported no usage records it as unavailable
    Given a <provider> turn for which the provider reported no token counts
    When the turn ends
    Then the turn's usage is recorded as unavailable

    Examples:
      | provider |
      | Codex    |
      | Claude   |

  @mc
  Scenario: Codex counts only what the turn used of a thread-wide total
    Given a Codex thread whose running total was 50000 tokens before a turn
    When the turn ends with a running total of 53000 tokens
    Then the turn is recorded as having used 3000 tokens

  @mc
  Scenario: Usage that arrives after a turn ended is not added to the next turn
    Given a Codex turn has ended
    When Codex reports a late token count for it during the next turn
    Then the late count is not recorded against the next turn

  @mc @priority-low
  Scenario: A turn's usage says when subagents ran in it
    Given a Claude turn in which the agent started a subagent
    When the turn completes
    Then the turn's usage says it covers the main agent only
    And it says subagents ran

  @mc @plugin-codex @priority-low
  Scenario: Fast and Ultrafast Codex cost what they bill
    Given Codex usage at Fast or Ultrafast speed
    When the Usage tab prices it
    Then Fast counts at 2x and Ultrafast at 6x the standard rate for models that bill so

  @mc @priority-low
  Scenario: A preview model is folded into the model it is mapped to
    Given the model prices map "example-preview" to "claude-opus-5-5"
    When usage is summed
    Then the preview model's tokens and cost count under "claude-opus-5-5" at that model's price
    And clearing the mapping lists the preview model on its own row again

  # Upstream #32219: usage mapped onto a Pi, Cursor or Antigravity model had no price, because those
  # providers show a name the price list does not know.
  @mc @backlog @priority-low
  Scenario Outline: Usage mapped onto a <provider> model is priced as that model
    Given the model prices map "example-preview" to the <provider> model "<shown>"
    And the price list knows that model as "<priced>"
    When usage is summed
    Then the preview model's tokens are priced at the rate of "<priced>"
    And none of them count as unpriced

    @plugin-pi
    Examples:
      | provider | shown                     | priced          |
      | Pi       | anthropic/claude-opus-4-6 | claude-opus-4-6 |

    @plugin-cursor
    Examples:
      | provider | shown              | priced        |
      | Cursor   | gpt-5.1-codex-high | gpt-5.1-codex |

    @plugin-antigravity
    Examples:
      | provider    | shown                       | priced                 |
      | Antigravity | gemini-3-flash-preview-high | gemini-3-flash-preview |

  # Upstream #23963: model price mappings that would loop are rejected before saving.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Model price mappings that loop cannot be saved
    Given the model prices map "model-a" to "model-b"
    When the user maps "model-b" to "model-a"
    Then the mapping says it would loop
    And the model prices cannot be saved until the loop is removed
    But clearing "model-a" to "model-b" and mapping "model-b" to "model-a" in one save is accepted

  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Model shares and order follow the selected metric
    Given the Usage page shows model shares
    When the user switches the metric from cost to tokens
    Then each model's share and the order of the list are by tokens
    And a model with an unknown price shows its real token share

  # Upstream #15632: provider summaries on Usage kept their declaration order whatever the
  # selected metric ranked first.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Provider summaries are ranked by the selected metric
    Given the usage shows Claude at $15 and 1M tokens and Codex at $5 and 2M tokens
    When the user views it by cost
    Then Claude's summary comes before Codex's
    And by tokens Codex's summary comes before Claude's
    But the chart and the per-day table keep each provider in the same place

  @backlog @mc @plugin-pi @priority-low
  Scenario: Pi's own sessions count towards usage
    Given Pi kept sessions in its session directory, one of them copied into a fork
    When the user opens Usage
    Then the Pi sessions' tokens and cost are included, with their extra costs
    And the entries the fork copied are counted once
    And each model keeps the name Pi gave it while priced by its bare model id

  # Upstream #30690: Pi stores sessions in the folder given by a --session-dir launch argument,
  # which Usage never read.
  @backlog @mc @plugin-pi @priority-low
  Scenario Outline: Pi sessions kept in a --session-dir folder count towards usage
    Given a Pi instance launches with "--session-dir <dir>"
    And Pi sessions were also started from a terminal into Pi's own session directory
    When the user opens Usage
    Then <counted>

    Examples:
      | dir              | counted                                                                       |
      | /srv/pi-sessions | the sessions in "/srv/pi-sessions" and in Pi's own directory are counted once |
      | pi-sessions      | only the sessions in Pi's own directory are counted                           |

  # Upstream #13809: Antigravity records named with effort or routing suffixes were left unpriced.
  @backlog @mc @plugin-antigravity @priority-low
  Scenario Outline: An Antigravity Gemini Flash variant is priced as its base model
    Given Antigravity's history records tokens for "<model>"
    When the user opens Usage
    Then those tokens are priced as "gemini-3-flash"

    Examples:
      | model                 |
      | gemini-3-flash-low    |
      | gemini-3-flash-high   |
      | gemini-3-flash-tiered |

  # Upstream #33661: Antigravity history can name a model only by a number, which a fixed table
  # left unknown or priced as the wrong model.
  @backlog @mc @plugin-antigravity @priority-low
  Scenario: Antigravity usage learns model names from its own history
    Given Antigravity's history records tokens for model 1319 without a name
    And another record in its history names model 1319 "Gemini 3.5 Flash"
    When the user opens Usage
    Then the tokens of model 1319 are counted and priced as "Gemini 3.5 Flash"
    And this works while no Antigravity session is connected
  # Upstream #33721: Mythos 5.2 had no price, so its usage was not costed.
  @mc @priority-low
  Scenario: Mythos 5.2 usage is priced at its Bedrock rate
    When a thread's usage includes Mythos 5.2 tokens
    Then their cost uses Mythos 5.2's Bedrock price
  # Upstream #20276: Claude writes copies of one request, and the first copy can carry only part
  # of the output, so keeping it undercounted subagent tokens and cost.
  @mc @plugin-claude
  Scenario: Copies of one Claude request count their fullest usage
    Given a Claude subagent transcript has two copies of one request
    And the first copy reports 10 output tokens and the second 900
    When the user opens Usage
    Then that request counts 900 output tokens, once
  # Upstream #25430: requests past a model's long-context threshold were priced at base rates, so
  # a large Codex request cost half what it did.
  @mc
  Scenario: A request past the long-context threshold is priced at the higher rate
    Given the price table charges "gpt-6-sol" more per token above 272,000 input tokens
    When a turn on "gpt-6-sol" sends 300,000 input tokens
    Then that request is priced at the long-context rate
  # Upstream #30859: a hung or slow Muse CLI blocked the whole Usage summary for 15 seconds.
  @backlog @mc @plugin-muse
  Scenario: Opening Usage does not wait on slow Muse home discovery
    Given the Muse CLI on PATH hangs while resolving its home directory
    When the user opens Usage
    Then other providers' usage totals appear right away while Muse refreshes in the background

  # Upstream #38158: mise's stand-in for a Muse that was never installed began downloading it at every
  # look at Usage, and the downloads cut short stayed on disk.
  @backlog @mc @plugin-muse @priority-low
  Scenario: Opening Usage never downloads Muse
    Given "muse" on the PATH is a mise shim for a Muse that is not installed
    When the user opens Usage twice
    Then mise downloads nothing and leaves no partial download behind
    And the other providers' usage is shown

  # Upstream #30683: OpenCode Go usage dropped its providerID and fell back to wrong bare-model rates.
  @mc @plugin-opencode
  Scenario: OpenCode Go usage is priced from opencode_go rates
    Given OpenCode recorded usage under providerID "opencode-go" for a model whose bare name has different reseller rates
    When the user opens Usage
    Then the MC prices that usage using the "opencode_go" rates rather than the bare model's rates
  # Upstream #35179: usage buckets estimated unpriced tokens from the share of unpriced records,
  # skewing unpriced token totals and cost per million tokens when record sizes differed.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Usage model details count the actual tokens of unpriced records
    Given a model has a small priced turn of 100 tokens and a large unpriced turn of 9,900 tokens
    When the user opens Usage and inspects that model's details
    Then the unpriced token count is 9,900 rather than a record-share estimate
    And the cost per million tokens reflects only the 100 priced tokens

  # Upstream #35423: Claude 1-hour ephemeral cache writes were priced at the 5-minute cache write
  # rate instead of the 1-hour rate when the model's pricing table includes a 1-hour rate.
  @mc @plugin-claude @shared @backlog-desktop @backlog-mobile
  Scenario: Claude 1-hour cache writes are priced at the 1-hour rate
    Given a Claude transcript records 400,000 five-minute cache-write tokens and 600,000 one-hour cache-write tokens
    And the model has a distinct 1-hour cache-write rate
    When the user views Claude Code usage cost
    Then the 600,000 one-hour cache-write tokens are billed at the 1-hour rate and the 400,000 at the 5-minute rate

  # Upstream #35497: Codex usage scanning dropped tokens when context counters rewound on resume
  # or compaction, and kept stale skipped-record warnings after transcripts were compressed.
  @mc @plugin-codex
  Scenario: Codex usage counts per-request ledgers across resume and replaces archived cache entries
    Given a Codex transcript contains identified per-request ledger records across a resume and compaction
    And an older uncompressed transcript was later archived
    When the MC scans Codex usage
    Then tokens are counted from the per-request ledger deduplicated by response ID with no dropped tokens
    And once the archived transcript is read, its stale uncompressed cache entry is replaced with no stale warning

  # Upstream #25711: show saved totals before scanning history.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Saved usage totals appear while history refreshes
    Given the MC has saved usage records and prices
    When the user opens Usage during a history scan
    Then the saved totals appear marked as refreshing
    And current totals replace them when the scan finishes

  # Upstream #36367: a repeated Codex usage snapshot adds no second charge.
  @mc @shared @plugin-codex @backlog-desktop @backlog-mobile
  Scenario: A repeated Codex usage snapshot adds no second charge
    Given Codex repeats an earlier cumulative total after newer usage records
    When the user checks the usage report
    Then the repeated snapshot adds no tokens and later increases count only once

  # Upstream #36727: keep default-home history after the default account moves.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Moving the default account keeps earlier usage
    Given the provider's default home contains usage history
    When the user changes the default account to use another home
    Then the usage report still includes the original home's history

  # Upstream #33725: refetch cached rates early for a model they do not list.
  @mc
  Scenario: A missing model rate prompts an early price refresh
    Given the cached daily rates omit a model that now has a published price
    When the MC scans usage of that model
    Then the same scan uses the newly fetched price

  # Upstream #33725: refetch cached rates early for a model they do not list.
  @mc
  Scenario: An unpriced model triggers only one successful check per price table
    Given the MC refreshed prices for a missing model and still found no rate
    When another scan finds the same model before the next daily refresh
    Then it reuses the table without requesting it again

  # Upstream #36237: Cursor account usage history fetched only personal usage events and missed
  # usage billed under a Cursor team membership.
  @backlog @mc @plugin-cursor
  Scenario: Cursor account usage history includes team usage alongside personal usage
    Given Cursor is signed in with Cursor account usage enabled and the user belongs to a Cursor team
    When the MC syncs Cursor account usage history
    Then team usage events are discovered and merged with personal usage events without duplicating entries

  # Upstream #38567: the history of a busy Cursor account was read in one piece, timed out and was thrown away every time.
  @backlog @mc @plugin-cursor
  Scenario: A large Cursor account's history is read in pieces that are kept
    Given Cursor account usage is enabled and 92 days of the account's history take longer to read than one read may
    When usage is refreshed several times
    Then the newest days are counted first and older days follow
    And what one read got is kept when the next one fails
    And once all of it has been read, a refresh reads only what is new

  # Upstream #24319: when Windows and a WSL backend pointed at the same shared provider transcript
  # directory, Usage counted those sessions twice. The desktop half is hal-c2#3259.
  @mc @desktop @backlog-desktop
  Scenario: Shared Windows and WSL provider transcript directories are counted once in Usage
    Given Windows and a WSL environment both read transcripts from the same underlying provider directory
    When the user views Usage across environments
    Then each shared transcript is counted only once

  # Upstream #30565: OpenCode 2 records automatic and manual compaction spend on dedicated
  # compaction messages, which were omitted from OpenCode usage totals.
  @mc @plugin-opencode
  Scenario: OpenCode usage totals include tokens and cost spent on OpenCode 2 compaction
    Given an OpenCode 2 session performed automatic or manual compaction with recorded token and cost usage
    When the MC computes usage totals for that session
    Then the compaction tokens and cost are included alongside assistant message usage

  # Upstream #30694: Grok usage deduplicated turns by session and per-process prompt counter,
  # dropping turns after a session resumed in a new process where the counter restarted.
  @mc @plugin-grok
  Scenario: Grok usage counts turns from resumed sessions without dropping restarted prompt indices
    Given a Grok session ran turns, resumed in a new process, and ran additional turns whose prompt counter restarted
    When the MC aggregates Grok usage
    Then turns from both the original and resumed processes are counted while exact duplicate events are still deduplicated
