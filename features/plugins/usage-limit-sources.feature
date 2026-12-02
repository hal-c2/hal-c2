# Sources:
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (HalC2.Plugins.UsageLimitSource)
#   apps/server-ex/lib/hal_c2/plugins.ex (usage_limit_sources/0, consume_usage_limit_reset_credit/4)
#   apps/server-ex/lib/hal_c2/plugins/host.ex (provider_usage_limits/3, usage_limit_sources_changed/1)
#   apps/server-ex/lib/hal_c2/usage_limit_sources.ex (pooling plugins' sources)
#   features/providers/usage-limits.feature (what clients do with the pooled accounts)
#   features/settings/usage-limit-sources.feature (the CLIProxyAPI plugin's hubs)

Feature: Plugins contribute usage limits
  A plugin that knows subscription limits this MC cannot read itself — a hub
  pooling accounts, say — reports them as usage limit sources. The MC pools
  every running plugin's sources next to its own providers' limits, and a
  reset credit is redeemed through the plugin that reported it. Core knows
  nothing about any one plugin's sources.

  Background:
    Given an MC the user administers

  @mc
  Scenario: A plugin's sources appear in limits next to the MC's providers
    Given a running plugin that reports a usage limit source with a Codex account
    When the MC reads its usage sources
    Then the plugin's Codex account appears in limits

  @mc
  Scenario: Two plugins' sources appear side by side
    Given two running plugins that each report a usage limit source
    When the MC reads its usage sources
    Then both sources appear in limits

  @mc
  Scenario: A reset credit is redeemed through the plugin that reported it
    Given a running plugin that reports an account with a banked reset credit
    When the user uses that plugin account's reset credit
    Then the plugin redeems it
    And its source is read again

  @mc
  Scenario: Turning a plugin off removes its sources and nothing else
    Given two running plugins that each report a usage limit source
    When the user turns one plugin off
    Then only the other plugin's source remains in limits

  @mc
  Scenario: A plugin that fails to report does not stop other sources
    Given a running plugin whose limits cannot be read
    And a running plugin that reports a usage limit source
    When the MC reads its usage sources
    Then the working plugin's source appears in limits

  @mc
  Scenario: With no such plugin, limits are the MC's providers alone
    Given no plugin that reports usage limit sources is running
    When the MC reads its usage sources
    Then no usage limit sources are reported
