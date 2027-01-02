# Sources:
#   https://github.com/pingdotgg/t3code/pull/38397
#   https://github.com/pingdotgg/t3code/pull/36755
#   https://github.com/pingdotgg/t3code/pull/19336
#   https://github.com/pingdotgg/t3code/pull/18168
#   https://github.com/pingdotgg/t3code/pull/11368
#   https://github.com/pingdotgg/t3code/pull/27760
#   docs/user/plugins.md (CLIProxyAPI hubs)
#   plugins/cliproxyapi/mc/usage_limits.ex (reading hubs, accounts, reset credit redemption)
#   plugins/cliproxyapi/mc/hubs.ex (the plugin's hubs and their keys)
#   plugins/cliproxyapi/mc/cliproxyapi.ex (the plugin's own proxy as a source)
#   plugins/cliproxyapi/ui/CliProxyApiPage.qml (adding and removing hubs)
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (the generic UsageLimitSource kind)
#   apps/server-ex/lib/hal_c2/usage_limit_sources.ex (pooling plugins' sources, refresh)
#   apps/server-ex/lib/hal_c2/web/socket.ex (usageLimitSources subscription)
#   packages/contracts/src/usageLimitSourceId.ts
#   apps/web/src/components/settings/UsageProviderSettings.tsx
#   apps/web/src/components/settings/AddUsageLimitSourceDialog.tsx
#   packages/shared/src/usageLimits.ts (hub accounts pooled with native ones, the hub wins redemption)
#   apps/desktop-qt/src/native/UsageController.cpp
#   apps/desktop-qt/src/native/ProviderSettingsController.cpp (adding and removing hubs)
#   apps/desktop-qt/tests/tst_ProvidersSettings.qml (the add and remove dialogs)
#   apps/tui/src/host/sections/usageHubs.ts, apps/tui/src/host/sections/usageLimits.ts

@priority-low @plugin-cliproxyapi
Feature: Usage limit sources
  A CLIProxyAPI hub pools many provider accounts. The CLIProxyAPI plugin adds
  the proxy it runs or connects to, and its hubs, as usage sources, putting
  their accounts' limits next to the machine's own in Limits. Without the
  plugin there are none; the MC's own providers report as they always did.
  Hubs are managed on the plugin's page, which the terminal client does not
  show yet. Clients pool the plugin's own proxy's accounts exactly as a hub's
  (the @shared scenarios below).

  Background:
    Given an MC the user administers

  @mc
  Scenario: A hub's accounts appear in limits
    Given the user added a hub at "https://hub.example" with its management key
    When the MC reads its usage sources
    Then the hub's Codex and Claude accounts appear in limits

  @mc
  Scenario: The plugin's own proxy's accounts appear in limits
    Given the CLIProxyAPI plugin is connected to its proxy, which holds Codex and Claude accounts
    When the MC reads its usage sources
    Then the proxy's Codex and Claude accounts appear in limits as "CLIProxyAPI"

  @mc
  Scenario: A hub at the plugin's own proxy is read once
    Given the CLIProxyAPI plugin is connected to its proxy, which holds Codex and Claude accounts
    And the user added a hub at that proxy's address, written another way
    When the MC reads its usage sources
    Then only "CLIProxyAPI" is listed, with the proxy's accounts

  @mc
  Scenario: The plugin's own proxy that does not answer is listed with the reason
    Given the CLIProxyAPI plugin connects to a proxy that does not answer
    When the MC reads its usage sources
    Then "CLIProxyAPI" is listed with no accounts, saying the proxy does not answer

  @mc
  Scenario: The management key is kept secret
    Given the user added a hub with its management key
    When a client reads the settings
    Then the settings do not hold the key

  # Hubs are managed on the plugin's page; proved by
  # plugins/cliproxyapi/test/tst_CliProxyApiPage.qml until this file's desktop
  # runner drives plugin pages.
  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: The plugin's page shows a hub without its key
    Given the user added a hub with its management key
    When the user opens the CLIProxyAPI page
    Then the plugin's page shows the hub without its key

  @mc
  Scenario: With the CLIProxyAPI plugin off, its hubs leave limits
    Given a hub "Team hub" whose accounts appear in limits
    When the user turns the CLIProxyAPI plugin off
    Then its accounts leave limits
    And no usage limit sources are reported

  @mc
  Scenario: Hubs configured in core settings move to the plugin
    Given settings written before hubs moved, with a hub and its key sealed by the MC
    When the CLIProxyAPI plugin first runs
    Then the hub is the plugin's, with its label, address and key
    And the hub's accounts appear in limits
    And core settings no longer hold the hub

  # The terminal client shows no plugin pages yet, so hubs cannot be managed
  # there; their accounts still appear in Limits (the scenarios below). Phones
  # show the page, so they manage hubs as the desktop does (the page's scenarios).
  @backlog @tui
  Scenario: Hubs are managed from the terminal client
    When the user opens the CLIProxyAPI page
    Then the user can add and remove hubs

  # Upstream #27760: teams keeping credentials in 1Password had to paste the management key in.
  @backlog-desktop @backlog-mobile @backlog-tui @mc @shared
  Scenario: A hub's management key can come from a secret provider
    Given the 1Password secret provider "Work" is set up
    When the user adds a hub whose management key is "op://vault/hub/key" in "Work"
    Then settings keep only "Work" and the reference, shown to clients as written
    And the MC reads the key through the reference each time it reads the hub
    And refreshing secrets reads the key again

  # Upstream #27760: an unreadable reference is reported, not sent as an empty key.
  @mc
  Scenario: A hub whose key reference cannot be read says so
    Given a hub's management key is a reference to "Work", which cannot be read
    When the MC reads its usage sources
    Then the hub reports that its key could not be read from the secret provider
    And the hub is not asked for anything with an empty key

  @mc
  Scenario: A key an interrupted change left behind is forgotten at the next start
    Given a hub's management key can be read from the secret provider "Work"
    And a key and a secret reference no hub uses, left by a change that was cut short
    When the CLIProxyAPI plugin starts again
    Then only the hub's own reference is kept, and no other key
    And the MC reads the key through the reference each time it reads the hub

  @mc
  Scenario: A hub that cannot be read keeps its place with an error
    Given a hub that is unreachable
    When the MC reads its usage sources
    Then the hub is still listed with the error

  # Upstream #38397: an account vanished from limits each time Claude refused the hub's read, and came back with the next one.
  @backlog @mc
  Scenario: A hub account whose limits are refused once keeps its last reading
    Given the hub "Team hub" reported the limits of the account "claude-ops"
    When the next read of "claude-ops" is refused with HTTP 429
    Then limits still show what "claude-ops" last reported
    But an account that was never read is listed as unreadable
    And a read refused right after a reset credit was spent does not bring back the limits from before it

  @mc
  Scenario: Redeeming a hub account's reset credit twice counts once
    Given a hub account with a banked reset credit
    When the redeem request is sent again after a dropped connection
    Then the hub counts one redemption

  @shared @backlog-mobile
  Scenario: A hub's accounts are pooled into limits
    Given the hub "Team hub" reports a Codex account
    When the user views limits
    Then Codex limits include the account "codex-ops" of the hub

  @shared @backlog-mobile
  Scenario: An account both a hub and this machine report counts once
    Given Codex is signed in here as "sam@example.com"
    And the hub "Team hub" reports the Codex account "sam@example.com"
    When the user views limits
    Then Codex limits count one account

  @shared @backlog-mobile
  Scenario: A hub that cannot be read is named in limits
    Given the hub "Team hub" cannot be read: "Hub unreachable."
    When the user views limits
    Then usage says "Team hub: Hub unreachable."

  # Upstream #18168: a hub failure is described by its kind, and an untrusted certificate
  # says how to make the server trust the hub's certificate authority.
  @mc
  Scenario Outline: A hub that cannot be read says why
    Given the hub "Team hub" <fails>
    When the user views limits
    Then usage names "Team hub" and says <reason>

    Examples:
      | fails                                           | reason                                                        |
      | presents a certificate from a private authority | its certificate is not trusted and how to trust its authority |
      | answers with HTTP 502                           | it answered with HTTP 502                                     |
      | does not answer in time                         | it timed out                                                  |

  @shared @backlog-mobile
  Scenario: A reset credit a hub also reports is spent through the hub
    Given Codex has a reset credit banked
    And the hub "Team hub" reports the Codex account "sam@example.com" with a banked reset credit
    When the user uses the reset credit and confirms
    Then the credit is spent through the hub

  # Hubs are managed on the plugin's page; proved by
  # plugins/cliproxyapi/test/tst_CliProxyApiPage.qml until this file's desktop
  # runner drives plugin pages.
  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: The user adds a hub
    When the user adds a hub with a URL and management key but no label
    Then the hub is listed under the hub's host name

  @mc
  Scenario: A hub whose URL names no host is still listed
    Given the user added a hub with the URL "localhost:8317" and no label
    When the user views limits
    Then the hub is listed under its id, with its error
    And its saved URL is left as it was

  # Upstream #19336: a hub served under a path is read at that path.
  @mc
  Scenario: A hub served under a path is read at that path
    Given the user adds the hub "https://tools.example/cliproxy"
    When the MC reads the hub's accounts
    Then it reads them from under "/cliproxy"
    And the hub's accounts appear in limits

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A hub cannot be added without a URL and key
    When the user fills in a URL but no management key
    Then the user cannot add the hub

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: The user removes a hub
    Given a hub "Team hub"
    When the user removes "Team hub" and confirms
    Then its key is deleted from the MC
    And its accounts leave limits
    And the hub itself is untouched

  # The desktop does not know what its own session may do yet.
  @backlog @desktop
  Scenario: A read-only connection cannot add hubs
    Given the user is connected with read-only access
    When the user opens usage providers
    Then the user cannot add a hub

  @backlog @desktop
  Scenario: With no hubs the list says so
    Given no hub is configured on the machine
    When the user opens usage providers
    Then the user is told "No usage providers configured."

  @backlog @desktop
  Scenario Outline: A hub is listed by its label or address
    Given a hub at "https://hub.example.ts.net:8318" that <state>
    When the user opens usage providers
    Then the hub is listed as "<title>" with "<detail>"

    Examples:
      | state                                  | title    | detail                                                 |
      | is labelled "Team hub"                 | Team hub | CLI Proxy · https://hub.example.ts.net:8318            |
      | is labelled "Team hub" and is disabled | Team hub | CLI Proxy · Disabled · https://hub.example.ts.net:8318 |

    # Dropped: contradicts the passing "The user adds a hub" (a hub with no label is listed under
    # its host name, the label plugins/cliproxyapi/mc/usage_limits.ex gives it). The web
    # showed the full URL (apps/web/src/components/settings/UsageProviderSettings.tsx). We keep what
    # works today (#241).
    @dropped
    Examples:
      | state                        | title                           | detail               |
      | has no label                 | https://hub.example.ts.net:8318 | CLI Proxy            |
      | has no label and is disabled | https://hub.example.ts.net:8318 | CLI Proxy · Disabled |

  @backlog @desktop
  Scenario: Adding a hub says whose accounts it shows and where the key stays
    When the user opens the dialog to add a hub on the machine "workstation"
    Then the dialog says it shows the quota of every account the hub pools, next to the providers on "workstation"
    And that the key stays on that machine
    And the label field says it defaults to the hub's host name

  @backlog @desktop
  Scenario Outline: A hub cannot be added without a URL and a key
    When the user fills in the URL "<url>" and the management key "<key>"
    Then adding the hub is <availability>

    Examples:
      | url                   | key      | availability |
      | https://hub.example   | secret   | available    |
      | https://hub.example   |          | not available |
      |                       | secret   | not available |
      | https://hub.example   |  (spaces) | not available |
      | (spaces)              | secret   | not available |

  @backlog @desktop
  Scenario: A hub is saved with its text trimmed
    When the user adds a hub with the URL " https://hub.example ", the key " secret " and the label " Team hub "
    Then the hub is saved with the URL "https://hub.example", the key "secret" and the label "Team hub"
    And it is switched on

  @backlog @desktop
  Scenario: Pressing Enter adds the hub
    Given the add hub dialog is filled in
    When the user presses Enter
    Then the hub is added and the dialog closes

  @backlog @desktop
  Scenario: Cancelling the add hub dialog leaves nothing behind
    Given the user typed a URL and a key in the add hub dialog
    When the user cancels
    Then the dialog closes and no hub is added
    And opening it again shows empty fields

  @backlog @desktop
  Scenario: Adding the same hub again updates it
    Given a hub at "https://hub.example" is already configured
    When the user adds a hub at "https://hub.example" with a new key
    Then there is still one hub at "https://hub.example"
    And it uses the new key

  @backlog @desktop
  Scenario: Hubs on different ports or hosts are different hubs
    Given a hub at "https://hub.example:8318" is configured
    When the user adds a hub at "https://hub.example:9000"
    And the user adds a hub at "https://hub-example.com"
    Then three hubs are listed

  @backlog @desktop
  Scenario: Removing a hub explains what goes and what stays
    Given a hub "Team hub"
    When the user chooses to remove "Team hub"
    Then the user is asked "Remove Team hub?"
    And told its management key is deleted from the MC, its accounts leave limits and the hub itself is untouched
    And told adding it again with the URL and key brings them back
    And cancelling keeps the hub

  @backlog @desktop
  Scenario: Hubs belong to the machine whose providers are being managed
    Given the user manages the providers of the machine "workstation"
    When the user adds a hub
    Then the hub is kept on "workstation" and not on any other machine

  # Upstream #36755: pressing Enter in the Add CLIProxyAPI hub dialog did nothing because the
  # Add hub footer button sat outside the form as a plain button.
  @backlog @desktop @priority-low
  Scenario: Pressing Enter in the Add CLIProxyAPI hub dialog submits a complete form
    Given the user opens the "Add hub" dialog in Usage providers and fills in the Hub URL and Management key
    When the user presses Enter in any of the hub text fields
    Then the dialog submits and adds the hub
    And pressing Enter while required fields are empty does not submit
