# Sources:
#   plugins/cliproxyapi/plugin.json (the providers:configure permission, the settings, the page)
#   plugins/cliproxyapi/mc/cliproxyapi.ex (the MC part: run or connect, the drain, the page's calls, the instances)
#   plugins/cliproxyapi/mc/proxy.ex (the cli-proxy-api process: start, restart with backoff, stop by its pid)
#   plugins/cliproxyapi/mc/release.ex (the tested release, the one the user chose, their download and checksum)
#   plugins/cliproxyapi/mc/instances.ex (standalone providers and local-provider takeover routes)
#   plugins/cliproxyapi/mc/models.ex (whose each model the proxy serves is, its version and name, the aliases)
#   apps/server-ex/lib/hal_c2/plugins/provider_routes.ex (the models a plugin's proxy serves, per instance)
#   plugins/cliproxyapi/mc/oauth.ex (redirect and device OAuth providers and sign-in state)
#   plugins/cliproxyapi/mc/config.ex (managed config overlaid on preserved user sections)
#   plugins/cliproxyapi/mc/usage.ex (usage summed per hour, account and model)
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (HalC2.Plugins.UsageSource, which Usage reads)
#   apps/server-ex/lib/hal_c2/usage.ex (plugin sources in server.getUsageSummary)
#   plugins/cliproxyapi/mc/requests.ex (sanitized recent requests and KPI summaries)
#   plugins/cliproxyapi/ui/CliProxyApiPage.ljos (the page)
#   CLIProxyAPI v8.1.35, router-for-me/CLIProxyAPI: internal/api/server_management_v8.go, config.example.yaml,
#     docs/management-api-v8.md, and its release notes from v8.1.30 to v8.1.35
#   docs/user/plugins.md (CLIProxyAPI)
#   https://github.com/hal-c2/hal-c2/issues/3916 (the page in a narrow window and at a larger text size)
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/cliproxyapi.feature
# against HalC2.Test.FakeCliProxyApi (the management API and the release downloads) and
# test/support/fake_cli_proxy_api.sh in place of the binary: the real one is never
# downloaded or run. The page's scenarios run in the desktop's tst_Features against a
# fake MC part (CliProxyApiSteps.cpp), and in the phone's, which shows the page as a tab too.
# The terminal client shows no plugin pages, so there are no @tui scenarios here; how
# Usage shows the proxy on each client is in providers/usage.feature.

@plugin-cliproxyapi
Feature: CLIProxyAPI
  The CLIProxyAPI plugin runs CLIProxyAPI on the machine, or connects to one already
  running, and routes Claude and Codex through it: "Claude via CLIProxyAPI" and "Codex
  via CLIProxyAPI" appear in Settings › Providers, and their agents use the accounts
  signed in to the proxy, taking turns, or the API keys given to it. Its page signs
  accounts in, shows what each account and model used, the proxy's log and the
  upstream API keys.

  Background:
    Given a fake CLIProxyAPI

  Rule: Run starts the proxy with the MC, keeps it running, and stops it with the plugin

    @mc
    Scenario: The plugin runs the proxy on its own config, bound to this machine
      Given the CLIProxyAPI plugin is set to run the fake binary
      When the user turns the CLIProxyAPI plugin on
      Then the proxy runs with the config in the plugin's data folder
      And the config listens on 127.0.0.1 at the plugin's port, with remote management off
      And the config keeps the proxy's accounts in the plugin's data folder
      And the management key and the client key are files only the user can read
      And the proxy was given the management key and the data folder
      And the page shows the proxy "running"

    @mc
    Scenario: A proxy that exits is started again, and the page says why it exited
      Given the CLIProxyAPI plugin runs the fake binary
      When the proxy exits saying "fatal: the proxy failed"
      Then the page shows the proxy "restarting" saying "the proxy failed"
      And the proxy runs again as a new process

    @mc
    Scenario: Turning the plugin off stops the proxy
      Given the CLIProxyAPI plugin runs the fake binary
      When the user turns the CLIProxyAPI plugin off
      Then the proxy's process has ended

    @mc
    Scenario: The plugin started again after a crash keeps the settings saved last
      Given the CLIProxyAPI plugin runs the fake binary
      When the user sets the CLIProxyAPI port to 18557
      And the plugin's server crashes
      Then the agent of "plugin_cliproxyapi_claude" is sent to "http://127.0.0.1:18557"

    @mc
    Scenario: A binary path that is not there says so, and runs nothing
      Given the CLIProxyAPI plugin is set to run "/nowhere/cli-proxy-api"
      When the user turns the CLIProxyAPI plugin on
      Then the page shows the proxy "failed" saying "is not a file this machine can run"
      And no proxy has run

  Rule: Each MC's proxy listens on a port of its own

    Two MCs on one machine, a release and a dev one say, each run a proxy. Without a
    port in the settings, the plugin picks one free on 127.0.0.1, keeps it in its data
    folder and points the instances there. A port the user set is the user's: taken,
    it is not tried again every minute.

    @mc
    Scenario: Without a port set, the proxy runs on a free port the plugin keeps
      Given the CLIProxyAPI plugin is set to run the fake binary without a port
      When the user turns the CLIProxyAPI plugin on
      Then the config listens on 127.0.0.1 at the port the plugin picked
      And the agent of "plugin_cliproxyapi_claude" is sent to the port the plugin picked
      When the user turns the CLIProxyAPI plugin off and on again
      Then the config listens on 127.0.0.1 at the port the plugin picked before

    @mc
    Scenario: An install whose proxy ran before keeps its port
      Given the plugin's data folder holds the config of a proxy that ran on port 18560
      And the CLIProxyAPI plugin is set to run the fake binary without a port
      When the user turns the CLIProxyAPI plugin on
      Then the config listens on 127.0.0.1 at port 18560
      And the agent of "plugin_cliproxyapi_claude" is sent to "http://127.0.0.1:18560"

    @mc
    Scenario: A port the plugin picked that another program takes is traded for a free one
      Given the CLIProxyAPI plugin runs the fake binary without a port
      When another program takes the proxy's port and the proxy restarts
      Then the proxy runs on another port the plugin picked
      And the agent of "plugin_cliproxyapi_claude" is sent to the port the plugin picked

    @mc
    Scenario: A picked port another CLIProxyAPI holds is traded with its refusal of the key
      Given the fake CLIProxyAPI refuses every management key saying "invalid management key"
      And the plugin picked the fake CLIProxyAPI's port
      And the CLIProxyAPI plugin is set to run the fake binary without a port
      When the user turns the CLIProxyAPI plugin on
      Then the page shows the proxy "blocked" saying "invalid management key"
      When another program takes the proxy's port and the proxy restarts
      Then the proxy runs on another port the plugin picked
      And the page shows the proxy "starting"

    @mc
    Scenario: A port the user set that another program holds stops the proxy and says so
      Given the CLIProxyAPI plugin runs the fake binary
      When another program takes the proxy's port and the proxy restarts
      Then the page shows the proxy "failed" saying "is in use by another program"
      And the proxy is not started again
      When the user sets the CLIProxyAPI port to 18561
      Then the proxy runs on port 18561

  Rule: Without a binary of its own, the plugin downloads the release it was tested with and checks it first

    @mc
    Scenario: The tested release is downloaded, checked against its checksums and run
      Given the CLIProxyAPI 8.1.35 release for this machine, with its checksums
      And the CLIProxyAPI plugin is set to run without a binary
      When the user turns the CLIProxyAPI plugin on
      Then the proxy runs from "bin/8.1.35/cli-proxy-api" in the plugin's data folder
      And the page shows the proxy "running"
      And the page shows the proxy running CLIProxyAPI 8.1.35, the tested release

    @mc
    Scenario: A download that does not match the checksums is not installed
      Given the CLIProxyAPI 8.1.35 release for this machine, with a checksum that does not match it
      And the CLIProxyAPI plugin is set to run without a binary
      When the user turns the CLIProxyAPI plugin on
      Then the page shows the proxy "failed" saying "does not match the release's checksum"
      And nothing is installed in the plugin's data folder
      And no proxy has run

    @mc
    Scenario: A newer release is offered, never downloaded until the user asks
      Given CLIProxyAPI 8.2.0 is released
      And the CLIProxyAPI plugin runs the fake binary
      Then the page offers CLIProxyAPI "8.2.0" as an update
      And the page shows the proxy running the binary it was set to, downloading nothing

    @mc
    Scenario: Switching to Connect while the release downloads connects at once
      Given the CLIProxyAPI 8.1.35 release for this machine, with its checksums
      And the fake CLIProxyAPI holds its release downloads
      And the CLIProxyAPI plugin is set to run without a binary
      When the user turns the CLIProxyAPI plugin on
      Then the page shows the proxy "downloading"
      When the user switches the CLIProxyAPI plugin to connect to it with the management key "their-secret"
      Then the page shows the proxy "connected"
      And the proxy lets agents in with the plugin's client key
      And no proxy has run

  Rule: The user updates the proxy from the page, and goes back to the tested release

    CLIProxyAPI releases often. The page offers a newer release than the one the plugin
    was tested with; the user's choice is kept in the plugin's data folder and runs
    until they go back, or until the plugin is updated to a tested release at least as
    new. Only the releases the plugin downloads are switched: a binary in its settings
    or on PATH is the user's to update.

    @mc
    Scenario: Updating to the newer release runs it, and it still runs after a restart
      Given the CLIProxyAPI 8.1.35 release for this machine, with its checksums
      And the CLIProxyAPI 8.2.0 release for this machine, with its checksums
      And CLIProxyAPI 8.2.0 is released
      And the CLIProxyAPI plugin runs without a binary
      When the user updates CLIProxyAPI to 8.2.0 on the page
      Then the proxy runs from "bin/8.2.0/cli-proxy-api" in the plugin's data folder
      And the page shows the proxy running CLIProxyAPI 8.2.0, not the tested 8.1.35
      And the page offers no update
      When the user turns the CLIProxyAPI plugin off and on again
      Then the proxy runs from "bin/8.2.0/cli-proxy-api" in the plugin's data folder
      And the page shows the proxy running CLIProxyAPI 8.2.0, not the tested 8.1.35

    @mc
    Scenario: Going back to the tested release runs it again without downloading it
      Given the CLIProxyAPI 8.1.35 release for this machine, with its checksums
      And the CLIProxyAPI 8.2.0 release for this machine, with its checksums
      And CLIProxyAPI 8.2.0 is released
      And the CLIProxyAPI plugin runs without a binary
      And the user updates CLIProxyAPI to 8.2.0 on the page
      When the user goes back to CLIProxyAPI 8.1.35 on the page
      Then the proxy runs from "bin/8.1.35/cli-proxy-api" in the plugin's data folder
      And the page shows the proxy running CLIProxyAPI 8.1.35, the tested release
      And the page offers CLIProxyAPI "8.2.0" as an update
      And CLIProxyAPI 8.1.35 was downloaded once
      And nothing of CLIProxyAPI 8.2.0 is left in the plugin's data folder
      When the user turns the CLIProxyAPI plugin off and on again
      Then the proxy runs from "bin/8.1.35/cli-proxy-api" in the plugin's data folder

    @mc
    Scenario: An update that does not match its checksums leaves the proxy running
      Given the CLIProxyAPI 8.1.35 release for this machine, with its checksums
      And the CLIProxyAPI 8.2.0 release for this machine, with a checksum that does not match it
      And CLIProxyAPI 8.2.0 is released
      And the CLIProxyAPI plugin runs without a binary
      When the user updates CLIProxyAPI to 8.2.0 on the page
      Then the page says CLIProxyAPI 8.2.0 was not installed, saying "does not match the release's checksum"
      And the same proxy still runs from "bin/8.1.35/cli-proxy-api" in the plugin's data folder
      And nothing of CLIProxyAPI 8.2.0 is left in the plugin's data folder
      When the user turns the CLIProxyAPI plugin off and on again
      Then the proxy runs from "bin/8.1.35/cli-proxy-api" in the plugin's data folder

    @mc
    Scenario: A binary set in the settings wins over the release the user chose
      Given the CLIProxyAPI 8.1.35 release for this machine, with its checksums
      And the CLIProxyAPI 8.2.0 release for this machine, with its checksums
      And CLIProxyAPI 8.2.0 is released
      And the CLIProxyAPI plugin runs without a binary
      And the user updates CLIProxyAPI to 8.2.0 on the page
      When the user sets the CLIProxyAPI plugin to run the fake binary
      Then the proxy runs the binary it was set to
      When the user tries to go back to CLIProxyAPI 8.1.35 on the page
      Then the page refuses, saying "switches only the releases it downloads"
      When the user clears the CLIProxyAPI plugin's binary
      Then the proxy runs from "bin/8.2.0/cli-proxy-api" in the plugin's data folder

  Rule: Connect uses a proxy the user runs, with its management key

    The management key goes with every call, so Connect speaks http only to a proxy on
    this machine; one elsewhere is reached over https, its certificate checked.

    @mc
    Scenario: Connect adds the plugin's client key to the proxy's and runs nothing
      Given the fake CLIProxyAPI lets agents in with the key "their-key"
      When the user connects the CLIProxyAPI plugin to it with the management key "their-secret"
      Then the page shows the proxy "connected"
      And the proxy lets agents in with "their-key" and the plugin's client key
      And the proxy was asked with the management key "their-secret"
      And no proxy has run

    @mc
    Scenario: A management key the proxy refuses is not tried again by itself
      Given the fake CLIProxyAPI refuses every management key saying "invalid management key"
      When the user connects the CLIProxyAPI plugin to it with the management key "wrong"
      Then the page shows the proxy "blocked" saying "invalid management key"
      When the page refreshes 3 times
      Then the proxy was refused once
      When the fake CLIProxyAPI takes the management key again and the user retries
      Then the page shows the proxy "connected"

    @mc
    Scenario: A proxy that keeps no usage still lets the plugin's agents in
      Given the fake CLIProxyAPI lets agents in with the key "their-key"
      And the fake CLIProxyAPI keeps no usage, saying "usage statistics are disabled"
      When the user connects the CLIProxyAPI plugin to it with the management key "their-secret"
      Then the page shows the proxy "connected"
      And the proxy lets agents in with "their-key" and the plugin's client key
      And the page shows no usage, saying "usage statistics are disabled"

    @mc
    Scenario: Connect over http to a proxy elsewhere is refused
      Given the CLIProxyAPI plugin runs the fake binary
      When the user saves Connect to "http://192.0.2.10:8317" with the management key "their-secret"
      Then the save is refused saying "use https for one elsewhere"

    @mc
    Scenario: Connect to an address with a query is refused
      Given the CLIProxyAPI plugin runs the fake binary
      When the user saves Connect to "https://proxy.example/gateway?tenant=blue" with the management key "their-secret"
      Then the save is refused saying "without a query (?) or fragment (#)"

    # A package that never ran has no code to check a save with, so turning it on is
    # refused instead and the settings are never used (hal-c2/hal-c2#1674): the refusal
    # is what proves the next two scenarios.
    @mc
    Scenario: Connect over http to a proxy elsewhere, saved while the plugin was off, is not used
      Given the user saves Connect to "http://192.0.2.10:8317" with the management key "their-secret"
      When the user tries to turn the CLIProxyAPI plugin on
      Then turning the CLIProxyAPI plugin on is refused saying "use https for one elsewhere"
      And no proxy has run
      And the fake CLIProxyAPI was asked nothing

    @mc
    Scenario: Connect over http to a proxy elsewhere, saved while the plugin was off, routes no agents there
      Given the user saves Connect to "http://192.0.2.10:8317" with the management key "their-secret"
      When the user tries to turn the CLIProxyAPI plugin on
      Then turning the CLIProxyAPI plugin on is refused saying "use https for one elsewhere"
      And Settings › Providers has no "plugin_cliproxyapi_claude"
      And Settings › Providers has no "plugin_cliproxyapi_codex"

    @mc
    Scenario: An instance the MC could not take out under refused Connect settings says so
      Given the CLIProxyAPI plugin runs the fake binary
      And the plugin's server is busy
      And Connect to "http://192.0.2.10:8317" with the management key "their-secret" was saved in its place
      And the settings file cannot be read
      When the plugin's server crashes
      Then Settings › Providers has "plugin_cliproxyapi_claude" named "Claude via CLIProxyAPI"
      And the page shows "Claude via CLIProxyAPI" as not removed, saying "Could not read"

    @mc
    Scenario: Connect put right after it was refused routes agents through the proxy
      Given the user saves Connect to "http://192.0.2.10:8317" with the management key "their-secret"
      And the user tries to turn the CLIProxyAPI plugin on
      And turning the CLIProxyAPI plugin on is refused saying "use https for one elsewhere"
      When the user saves Connect to the fake CLIProxyAPI with the management key "their-secret"
      And the user turns the CLIProxyAPI plugin on
      Then Settings › Providers has "plugin_cliproxyapi_claude" named "Claude via CLIProxyAPI"
      And Settings › Providers has "plugin_cliproxyapi_codex" named "Codex via CLIProxyAPI"

    @mc
    Scenario: Run put in place of a refused Connect routes agents through the proxy it runs
      Given the user saves Connect to "http://192.0.2.10:8317" with the management key "their-secret"
      And the user tries to turn the CLIProxyAPI plugin on
      And turning the CLIProxyAPI plugin on is refused saying "use https for one elsewhere"
      When the user switches the CLIProxyAPI plugin to run the fake binary
      And the user turns the CLIProxyAPI plugin on
      Then Settings › Providers has "plugin_cliproxyapi_claude" named "Claude via CLIProxyAPI"
      And Settings › Providers has "plugin_cliproxyapi_codex" named "Codex via CLIProxyAPI"
      And the page shows the proxy "running"

    @mc
    Scenario: A proxy replaced at the same address is given the client key again
      Given the fake CLIProxyAPI lets agents in with the key "their-key"
      When the user connects the CLIProxyAPI plugin to it with the management key "their-secret"
      Then the proxy lets agents in with "their-key" and the plugin's client key
      When the fake CLIProxyAPI stops answering
      And the page refreshes
      And a fresh fake CLIProxyAPI answers in its place, letting agents in with the key "their-key"
      And the page refreshes
      Then the proxy lets agents in with "their-key" and the plugin's client key

    @mc
    Scenario: A client key the proxy did not take is added again on the next drain
      Given the fake CLIProxyAPI lets agents in with the key "their-key"
      And the fake CLIProxyAPI answers the next "PUT /config/access/api-keys" with 500 saying "config is read-only"
      When the user connects the CLIProxyAPI plugin to it with the management key "their-secret"
      Then the proxy lets agents in only with "their-key"
      When the page refreshes
      Then the proxy lets agents in with "their-key" and the plugin's client key

    @mc
    Scenario: Sandboxed reviews find the proxy again after the MC's provider routes restart
      Given the fake CLIProxyAPI lets agents in with the key "their-key"
      When the user connects the CLIProxyAPI plugin to it with the management key "their-secret"
      Then sandboxed reviews go through the plugin's proxy
      When the MC's provider routes restart
      Then sandboxed reviews have no proxy of the plugin's
      When the page refreshes
      Then sandboxed reviews go through the plugin's proxy

    @mc
    Scenario: A management key refused part way through a drain is not sent again
      Given the fake CLIProxyAPI answers the next "GET /observability/logs" with 401 saying "invalid management key"
      When the user connects the CLIProxyAPI plugin to it with the management key "their-secret"
      Then the page shows the proxy "blocked" saying "invalid management key"
      And the proxy was asked nothing after "GET /observability/logs"

  Rule: Accounts sign in through the proxy, from any device, by pasting the address the browser ends on

    The proxy signs an account in with OAuth. Its provider sends the browser back to an
    address on the machine the browser runs on, which nothing answers; the page asks
    the user to paste that address, and the proxy finishes the sign-in from it. That
    works the same from the MC's own machine, another computer or a phone.

    @mc
    Scenario: Signing in to Claude by pasting the address the browser ended on
      Given the CLIProxyAPI plugin runs the fake binary
      When the user signs in to "claude" from the page
      Then the page gives the proxy's sign-in address for "claude"
      And the sign-in is one the user finishes by pasting the address
      When the user pastes the address the browser ended on
      Then the page lists the "claude" account "user@example.com"
      And no sign-in is waiting

    @mc
    Scenario: Signing in to Claude finishes automatically when the browser redirects to localhost
      Given the CLIProxyAPI plugin runs the fake binary
      And the fake CLIProxyAPI hands out a localhost callback sign-in address
      When the user signs in to "claude" from the page
      Then the sign-in is listening for a localhost callback
      When the browser opens the localhost callback with code "auto-code"
      Then the browser receives a signed-in confirmation page
      And the page lists the "claude" account "user@example.com"
      And no sign-in is waiting
      And the localhost callback port is free again

    @mc
    Scenario: Pasting the callback address still works as backup while listening on localhost
      Given the CLIProxyAPI plugin runs the fake binary
      And the fake CLIProxyAPI hands out a localhost callback sign-in address
      When the user signs in to "claude" from the page
      Then the sign-in is listening for a localhost callback
      When the user pastes the address the browser ended on
      Then the page lists the "claude" account "user@example.com"
      And no sign-in is waiting
      And the localhost callback port is free again

    @mc
    Scenario: A sign-in the provider refused says why
      Given the CLIProxyAPI plugin runs the fake binary
      When the user signs in to "codex" from the page
      And the user pastes an address the provider ended with the error "access_denied"
      Then the sign-in failed saying "access_denied"

    @mc
    Scenario: A sign-in the user cancels is cancelled on the proxy too
      Given the CLIProxyAPI plugin runs the fake binary
      When the user signs in to "claude" from the page
      And the user cancels the sign-in from the page
      Then no sign-in is waiting
      And the proxy was told to forget the sign-in

    @mc
    Scenario: A sign-in waiting on the proxy is dropped when the proxy moves
      Given the CLIProxyAPI plugin runs the fake binary
      When the user signs in to "claude" from the page
      And the user sets the CLIProxyAPI port to 18558
      Then no sign-in is waiting

    @mc
    Scenario: A sign-in address that is not a web address is not given to the page
      Given the CLIProxyAPI plugin runs the fake binary
      And the fake CLIProxyAPI hands out the sign-in address "javascript:alert(1)"
      When the user tries to sign in to "claude" from the page
      Then the page's call fails saying "not http or https"
      And no sign-in is waiting

    @mc @desktop @mobile @backlog-mobile
    Scenario Outline: Additional redirect OAuth providers finish through the same callback
      Given the CLIProxyAPI plugin runs the fake binary
      When the user signs in to "<provider>" from the page
      Then the page gives the proxy's sign-in address for "<provider>"
      When the user pastes the address the browser ended on
      Then the page lists the "<provider>" account "user@example.com"
      And no sign-in is waiting

      Examples:
        | provider     |
        | antigravity  |
        | devin        |

    @mc @desktop @mobile @backlog-mobile
    Scenario Outline: Device OAuth providers show a code and finish when the user approves it
      Given the CLIProxyAPI plugin runs the fake binary
      When the user signs in to "<provider>" from the page
      Then the page gives a device sign-in for "<provider>" with the code "ABCD-1234"
      When the provider approves the device sign-in
      And the page refreshes
      Then the page lists the "<provider>" account "user@example.com"
      And no sign-in is waiting

      Examples:
        | provider |
        | kimi     |
        | kimi-ai  |
        | xai      |
        | meta     |

    @mc @desktop @mobile @backlog-mobile
    Scenario: An OAuth provider contributed by a proxy plugin can start a device sign-in
      Given the CLIProxyAPI plugin runs the fake binary
      And the fake CLIProxyAPI offers a "device" OAuth provider "zai" named "Z.ai"
      When the page refreshes
      Then the page offers the OAuth provider "zai" named "Z.ai" with a "device" flow
      When the user signs in to "zai" from the page
      Then the page gives a device sign-in for "zai" with the code "ABCD-1234"

    @mc @desktop @mobile @backlog-mobile
    Scenario: Reauthentication can target one credential
      Given the CLIProxyAPI plugin runs the fake binary
      When the user signs in to "claude" for credential "one.json" at auth index 2
      Then the proxy was asked to start sign-in for credential "one.json" at auth index 2

    @mc
    Scenario: An account can be switched off and removed
      Given the CLIProxyAPI plugin runs the fake binary
      And the proxy has the "claude" account "user@example.com"
      When the user switches the account "user@example.com" off
      Then the page lists the account "user@example.com" as off
      When the user removes the account "user@example.com"
      Then the page lists no accounts

  Rule: Usage is summed per day, account and model, and kept for 30 days

    @mc
    Scenario: What the proxy handed out is summed per account and model
      Given the CLIProxyAPI plugin runs the fake binary
      And the proxy has the "claude" account "user@example.com"
      And the proxy handed out these requests today:
        | account                         | model           | input | output | failed |
        | claude-user@example.com.json    | claude-sonnet-4 | 100   | 20     | false  |
        | claude-user@example.com.json    | claude-sonnet-4 | 50    | 5      | true   |
        | codex-other.json                | gpt-5           | 10    | 1      | false  |
      When the page refreshes
      Then the page shows today's usage:
        | account          | model           | requests | failed | input | output |
        | user@example.com | claude-sonnet-4 | 2        | 1      | 150   | 25     |
        | codex-other.json | gpt-5           | 1        | 0      | 10    | 1      |

  Rule: What the proxy handed out shows in Usage, beside the totals and not in them

    # The agents HAL-C2 routes through the proxy write their own transcripts, which Usage
    # already counts, and a proxy record does not say which client sent it. So the proxy is
    # a source of its own that never adds to the totals.
    @mc
    Scenario: Usage shows the proxy's requests beside the totals
      Given the CLIProxyAPI plugin runs the fake binary
      And no agent has a transcript on this machine
      And the proxy has the "claude" account "user@example.com"
      And the proxy handed out these requests today:
        | account                      | model           | input | output | failed |
        | claude-user@example.com.json | claude-sonnet-4 | 100   | 20     | false  |
        | claude-user@example.com.json | claude-sonnet-4 | 50    | 5      | true   |
        | codex-other.json             | gpt-5           | 10    | 1      | false  |
      When the page refreshes
      And the user opens Usage
      Then Usage shows "CLIProxyAPI" beside the totals with 3 requests and 186 tokens
      And Usage shows what each of the proxy's accounts used, the most tokens first:
        | account          | requests | tokens |
        | user@example.com | 2        | 175    |
        | codex-other.json | 1        | 11     |
      And the proxy's "claude-sonnet-4" requests are in the hour they were handed out
      And Usage marks the proxy as counted by the agents' own transcripts

    # A Claude and a Codex sign-in of one email are two accounts, told apart by provider.
    @mc
    Scenario: Two accounts of one email are told apart in Usage
      Given the CLIProxyAPI plugin runs the fake binary
      And no agent has a transcript on this machine
      And the proxy has the "claude" account "user@example.com"
      And the proxy has the "codex" account "user@example.com"
      And the proxy handed out these requests today:
        | account                      | model           | input | output | failed |
        | claude-user@example.com.json | claude-sonnet-4 | 100   | 20     | false  |
        | codex-user@example.com.json  | gpt-5           | 10    | 1      | false  |
      When the page refreshes
      And the user opens Usage
      Then Usage shows what each of the proxy's accounts used, the most tokens first:
        | account                   | requests | tokens |
        | user@example.com (Claude) | 1        | 120    |
        | user@example.com (Codex)  | 1        | 11     |

  Rule: Upstream API keys are kept on the proxy and shown masked

    @mc
    Scenario: Adding and removing an upstream key
      Given the CLIProxyAPI plugin runs the fake binary
      When the user adds the "claude" API key "sk-ant-abcdefghijklmnop" with the base URL "https://api.example.com"
      Then the page shows the "claude" key "sk-a…mnop" with the base URL "https://api.example.com"
      And the page never shows the key "sk-ant-abcdefghijklmnop"
      When the user removes the "claude" key "sk-a…mnop"
      Then the page shows no upstream keys

    @mc @desktop @mobile @backlog-mobile
    Scenario Outline: Every upstream API key family is supported
      Given the CLIProxyAPI plugin runs the fake binary
      When the user adds the "<provider>" API key "sk-test-abcdefghijklmnop" with the base URL "https://api.example.com"
      Then the page shows the "<provider>" key "sk-t…mnop" with the base URL "https://api.example.com"
      And the page never shows the key "sk-test-abcdefghijklmnop"
      When the user removes the "<provider>" key "sk-t…mnop"
      Then the page shows no upstream keys

      Examples:
        | provider             |
        | claude               |
        | codex                |
        | gemini               |
        | vertex               |
        | xai                  |
        | meta                 |
        | interactions         |
        | openai-compatibility |

    @mc @desktop @mobile @backlog-mobile
    Scenario: An OpenAI-compatible key group keeps its name, models and priority
      Given the CLIProxyAPI plugin runs the fake binary
      When the user adds an "openai-compatibility" key "sk-group-abcdefghijklmnop" in group "Team" with priority 7 and model "gpt-5" aliased "latest"
      Then the page shows the "openai-compatibility" key group "Team" with priority 7 and model "gpt-5" aliased "latest"
      And the page never shows the key "sk-group-abcdefghijklmnop"

    @mc
    Scenario: A key the proxy refuses shows the proxy's own message
      Given the CLIProxyAPI plugin runs the fake binary
      And the fake CLIProxyAPI refuses API keys saying "claude-api-key[0]: unsupported field"
      When the user adds the "claude" API key "sk-ant-abcdefghijklmnop"
      Then the page's call fails saying "claude-api-key[0]: unsupported field"

    @mc
    Scenario: Removing a key removes that key, though another was added on the proxy since
      Given the CLIProxyAPI plugin runs the fake binary
      And the user adds the "claude" API key "sk-ant-abcdefghijklmnop" with the base URL "https://api.example.com"
      And the "claude" key "sk-ant-zyxwvutsrqpo" was added first on the proxy since
      When the user removes the "claude" key "sk-a…mnop"
      Then the proxy holds only the "claude" key "sk-ant-zyxwvutsrqpo"

    @mc
    Scenario: A key list the proxy failed to give is not taken for none
      Given the CLIProxyAPI plugin runs the fake binary
      And the user adds the "claude" API key "sk-ant-abcdefghijklmnop" with the base URL "https://api.example.com"
      And the fake CLIProxyAPI answers the next "GET /config/api-keys/claude" with 500 saying "config is being written"
      When the user adds the "claude" API key "sk-ant-zyxwvutsrqpo"
      Then the page's call fails saying "config is being written"
      And the proxy holds only the "claude" key "sk-ant-abcdefghijklmnop"

    @mc
    Scenario: A key added is kept for the proxy's next start, though the proxy did not list it
      Given the CLIProxyAPI plugin runs the fake binary
      And the user adds the "claude" API key "sk-ant-abcdefghijklmnop" with the base URL "https://api.example.com"
      And the fake CLIProxyAPI answers the next "GET /config/api-keys" with 500 saying "busy"
      When the user sets the CLIProxyAPI port to 18559
      Then the proxy starts with the "claude" key "sk-ant-abcdefghijklmnop"

  Rule: The page shows the proxy's log

    @mc
    Scenario: New log lines are shown and the log can be cleared
      Given the CLIProxyAPI plugin runs the fake binary
      When the proxy logs "POST /v1/messages 200" and the page refreshes
      Then the page shows the log line "POST /v1/messages 200"
      When the user clears the log
      Then the page shows the proxy's own output in place of the log

    @mc
    Scenario: A proxy at another address does not show the first one's log
      Given the CLIProxyAPI plugin runs the fake binary
      When the proxy logs "POST /v1/messages 200" and the page refreshes
      Then the page shows the log line "POST /v1/messages 200"
      When the user sets the CLIProxyAPI port to 18559
      Then the page shows no log lines

  Rule: Claude and Codex via CLIProxyAPI follow the proxy, and the user's edits stand

    "Claude via CLIProxyAPI" and "Codex via CLIProxyAPI" are the plugin's: it changes
    what routes them through the proxy when the port or the key changes. The rest is
    the user's to rename, switch off or delete; one the user deletes stays deleted
    until the user adds it back from the plugin's page. An instance the user already
    has under one of the plugin's ids stays the user's, and the page says so.

    @mc
    Scenario: The plugin adds Claude and Codex, routed through the proxy
      Given the CLIProxyAPI plugin runs the fake binary
      Then Settings › Providers has "plugin_cliproxyapi_claude" named "Claude via CLIProxyAPI"
      And the agent of "plugin_cliproxyapi_claude" is sent to the proxy with the plugin's client key and no API key
      And the agent of "plugin_cliproxyapi_claude" keeps its Claude home in the plugin's data folder
      And Settings › Providers has "plugin_cliproxyapi_codex" named "Codex via CLIProxyAPI"
      And the agent of "plugin_cliproxyapi_codex" uses the proxy as its model provider, with the plugin's client key

    @mc @desktop @mobile @backlog-mobile
    Scenario: An extra standalone provider is added only on request and kept across restarts
      Given the CLIProxyAPI plugin runs the fake binary
      When the user adds standalone provider "opencode"
      Then Settings › Providers has "plugin_cliproxyapi_opencode" named "OpenCode via CLIProxyAPI"
      And the standalone OpenCode provider uses the proxy with the plugin's client key
      When the user turns the CLIProxyAPI plugin off and on again
      Then Settings › Providers has "plugin_cliproxyapi_opencode" named "OpenCode via CLIProxyAPI"

    @mc
    Scenario: A new port moves the instances to it, keeping the user's name
      Given the CLIProxyAPI plugin runs the fake binary
      And the user renamed "plugin_cliproxyapi_claude" to "Claude (pool)"
      When the user sets the CLIProxyAPI port to 18555
      Then the agent of "plugin_cliproxyapi_claude" is sent to "http://127.0.0.1:18555"
      And the agent of "plugin_cliproxyapi_codex" is sent to "http://127.0.0.1:18555/v1"
      And Settings › Providers has "plugin_cliproxyapi_claude" named "Claude (pool)"
      And the proxy runs again as a new process

    @mc
    Scenario: Turning the plugin off takes its instances out, and on again brings them back
      Given the CLIProxyAPI plugin runs the fake binary
      When the user turns the CLIProxyAPI plugin off
      Then Settings › Providers has no "plugin_cliproxyapi_claude"
      And Settings › Providers has no "plugin_cliproxyapi_codex"
      When the user turns the CLIProxyAPI plugin on
      Then Settings › Providers has "plugin_cliproxyapi_claude" named "Claude via CLIProxyAPI"
      And Settings › Providers has "plugin_cliproxyapi_codex" named "Codex via CLIProxyAPI"

    @mc
    Scenario: An instance the user deleted stays deleted until the user adds it back
      Given the CLIProxyAPI plugin runs the fake binary
      When the user deletes "plugin_cliproxyapi_codex" in Settings › Providers
      Then the page shows "Codex via CLIProxyAPI" as removed
      When the user sets the CLIProxyAPI port to 18556
      And the user turns the CLIProxyAPI plugin off and on again
      Then Settings › Providers has no "plugin_cliproxyapi_codex"
      And Settings › Providers has "plugin_cliproxyapi_claude" named "Claude via CLIProxyAPI"
      When the user adds "Codex via CLIProxyAPI" back from the page
      Then Settings › Providers has "plugin_cliproxyapi_codex" named "Codex via CLIProxyAPI"

    @mc
    Scenario: An instance the user deleted while the plugin was down stays deleted
      Given the CLIProxyAPI plugin runs the fake binary
      And the plugin's server is busy
      When the user deletes "plugin_cliproxyapi_codex" in Settings › Providers
      And the plugin's server crashes
      Then the page shows "Codex via CLIProxyAPI" as removed
      And Settings › Providers has no "plugin_cliproxyapi_codex"

    @mc
    Scenario: An instance of the user's under the plugin's id stays theirs, and the page says why
      Given the user has a Codex instance of their own as "plugin_cliproxyapi_codex" named "My Codex"
      And the CLIProxyAPI plugin runs the fake binary
      Then Settings › Providers has "plugin_cliproxyapi_codex" named "My Codex"
      And the page shows "Codex via CLIProxyAPI" as not added, saying "a provider instance of the user's"
      And Settings › Providers has "plugin_cliproxyapi_claude" named "Claude via CLIProxyAPI"

    @mc
    Scenario: Adding back an instance the user has taken the id of says so, and keeps saying it
      Given the CLIProxyAPI plugin runs the fake binary
      When the user deletes "plugin_cliproxyapi_codex" in Settings › Providers
      Then the page shows "Codex via CLIProxyAPI" as removed
      Given the user has a Codex instance of their own as "plugin_cliproxyapi_codex" named "My Codex"
      When the user adds "Codex via CLIProxyAPI" back from the page
      Then the page shows "Codex via CLIProxyAPI" as not added, saying "a provider instance of the user's"
      When the user turns the CLIProxyAPI plugin off and on again
      Then the page shows "Codex via CLIProxyAPI" as not added, saying "a provider instance of the user's"
      And Settings › Providers has "plugin_cliproxyapi_codex" named "My Codex"

  Rule: Local providers can be taken over without duplicate instances

    @mc @desktop @mobile @backlog-mobile
    Scenario: Local providers route through the proxy and standalone instances return when takeover ends
      Given the local providers are installed:
        | name     | instance      | driver      | agent      |
        | claude   | claudeAgent   | claudeAgent |            |
        | codex    | codex         | codex       |            |
        | opencode | opencode      | opencode    |            |
        | pi       | pi            | pi          |            |
        | gemini   | gemini-local  | acpRegistry | gemini-cli |
      And the CLIProxyAPI plugin runs the fake binary
      When the user enables local provider takeover
      Then the local provider routes point at the proxy without duplicates
      And the page shows local provider "claude" as "routed" on "claudeAgent"
      And the page shows local provider "gemini" as "routed" on "gemini-local"
      And Settings › Providers has no "plugin_cliproxyapi_claude"
      And Settings › Providers has no "plugin_cliproxyapi_codex"
      And the local Claude account files stay where the user keeps them
      When the user turns the CLIProxyAPI plugin off and on again
      Then the local provider routes point at the proxy without duplicates
      When the user disables local provider takeover
      Then no local providers are routed through the plugin
      And Settings › Providers has "plugin_cliproxyapi_claude" named "Claude via CLIProxyAPI"
      And Settings › Providers has "plugin_cliproxyapi_codex" named "Codex via CLIProxyAPI"

    @mc @desktop @mobile @backlog-mobile
    Scenario: Takeover can be limited to one local provider
      Given the local providers are installed:
        | name   | instance    | driver      | agent |
        | claude | claudeAgent | claudeAgent |       |
        | codex  | codex       | codex       |       |
      And the CLIProxyAPI plugin runs the fake binary
      When the user enables local provider takeover only for "codex"
      Then the page shows local provider "codex" as "routed" on "codex"
      And Settings › Providers has no "plugin_cliproxyapi_codex"
      And Settings › Providers has "plugin_cliproxyapi_claude" named "Claude via CLIProxyAPI"
      And the local provider "claudeAgent" has no plugin route

    @mc @desktop @mobile @backlog-mobile
    Scenario: A selected provider that is not installed says so
      Given the CLIProxyAPI plugin runs the fake binary
      When the user enables local provider takeover only for "qwen"
      Then the page shows local provider "qwen" as "not_installed" on "qwen"

  Rule: The Claude and Codex pickers list what the proxy serves

    An agent's CLI knows only the models it was built with: Claude Code runs "opus" as
    the Opus of its own release, and Codex never asks a proxy what it serves. The
    plugin reads that from the proxy, and the pickers of the instances that go through
    it list those models beside the CLI's. "opus", "sonnet", "haiku" and "fable" run the
    newest one the proxy serves. The other providers' pickers are their agents' own.

    @mc
    Scenario: Claude lists the proxy's models, and "opus" runs its newest Opus
      Given the installed Claude lists its models
      And the fake CLIProxyAPI serves the models "claude-opus-5-5, claude-opus-5-6, claude-opus-5-5-high, claude-sonnet-5-6, claude-3-5-haiku-20241022, gemini-3.1-pro, gpt-6.3-astra"
      When the CLIProxyAPI plugin runs the fake binary
      Then the model picker of "plugin_cliproxyapi_claude" comes to list:
        | model                     | name                   | runs              | older |
        | opus                      | Opus 5.6               | claude-opus-5-6   | no    |
        | sonnet                    | Sonnet 5.6             | claude-sonnet-5-6 | no    |
        | claude-opus-5-5           | Claude Opus 5.5        |                   | yes   |
        | claude-opus-5-5-high      | Claude Opus 5.5 (High) |                   | yes   |
        | claude-3-5-haiku-20241022 | Claude Haiku 3.5       |                   | no    |
      And the model picker of "plugin_cliproxyapi_claude" does not list "gemini-3.1-pro"
      And the model picker of "plugin_cliproxyapi_claude" does not list "gpt-6.3-astra"
      And the model picker of "claudeAgent" does not list "claude-opus-5-5-high"
      And the agent of "claudeAgent" runs its own models

    @mc
    Scenario: Codex lists the OpenAI models the proxy serves that it does not know
      Given the installed Claude lists its models
      And the fake CLIProxyAPI serves the models "claude-opus-5-6, gpt-7, gpt-7.1-codex, gpt-image-2, codex-auto-review"
      When the CLIProxyAPI plugin runs the fake binary
      Then the model picker of "plugin_cliproxyapi_codex" comes to list:
        | model         | name          | runs | older |
        | gpt-7         | GPT-7         |      | no    |
        | gpt-7.1-codex | GPT-7.1-Codex |      | no    |
      And the model picker of "plugin_cliproxyapi_codex" does not list "claude-opus-5-6"
      And the model picker of "plugin_cliproxyapi_codex" does not list "gpt-image-2"
      And the model picker of "plugin_cliproxyapi_codex" does not list "codex-auto-review"
      And the model picker of "codex" does not list "gpt-7"

    @mc
    Scenario: The proxy is asked again when its accounts change, not on every round
      Given the installed Claude lists its models
      And the fake CLIProxyAPI serves the models "claude-opus-5-5"
      And the CLIProxyAPI plugin runs the fake binary
      When the CLIProxyAPI plugin's timer comes round 3 times
      Then the proxy was asked for its models 2 times
      When a new account "new@example.com" on the fake CLIProxyAPI brings the model "claude-opus-5-6"
      And the CLIProxyAPI plugin's timer comes round 3 times
      Then the proxy was asked for its models 4 times
      And the model picker of "plugin_cliproxyapi_claude" comes to list:
        | model | name     | runs            | older |
        | opus  | Opus 5.6 | claude-opus-5-6 | no    |

    @mc
    Scenario: Refreshing the providers' models asks the proxy again
      Given the installed Claude lists its models
      And the fake CLIProxyAPI serves the models "claude-opus-5-5"
      And the CLIProxyAPI plugin runs the fake binary
      When the fake CLIProxyAPI serves the models "claude-opus-5-5, claude-opus-5-6"
      And the user refreshes the models of "plugin_cliproxyapi_claude"
      Then the model picker of "plugin_cliproxyapi_claude" comes to list:
        | model | name     | runs            | older |
        | opus  | Opus 5.6 | claude-opus-5-6 | no    |

    @mc
    Scenario: A proxy that will not say what it serves changes nothing
      Given the installed Claude lists its models
      And the fake CLIProxyAPI serves the models "claude-opus-5-6"
      And the CLIProxyAPI plugin runs the fake binary
      And the model picker of "plugin_cliproxyapi_claude" comes to list:
        | model | name     | runs            | older |
        | opus  | Opus 5.6 | claude-opus-5-6 | no    |
      When the fake CLIProxyAPI refuses agents saying "Invalid API key"
      And the page refreshes
      Then the page shows the proxy "running"
      And the model picker of "plugin_cliproxyapi_claude" comes to list:
        | model | name     | runs            | older |
        | opus  | Opus 5.6 | claude-opus-5-6 | no    |

    @mc
    Scenario: An Opus the user set for the instance stands
      Given the installed Claude lists its models
      And the fake CLIProxyAPI serves the models "claude-opus-5-5, claude-opus-5-6"
      And the CLIProxyAPI plugin runs the fake binary
      When the user sets "ANTHROPIC_DEFAULT_OPUS_MODEL" to "claude-opus-5-5" on "plugin_cliproxyapi_claude"
      Then the model picker of "plugin_cliproxyapi_claude" comes to list:
        | model | name            | runs            | older |
        | opus  | claude-opus-5-5 | claude-opus-5-5 | no    |

    @mc
    Scenario: A local Claude taken over lists the proxy's models until takeover ends
      Given the installed Claude lists its models
      And the fake CLIProxyAPI serves the models "claude-opus-5-6, claude-opus-5-5-high"
      And the CLIProxyAPI plugin runs the fake binary
      When the user enables local provider takeover
      Then the agent of "claudeAgent" runs "opus" as "claude-opus-5-6"
      And the model picker of "claudeAgent" lists "claude-opus-5-5-high"
      When the user disables local provider takeover
      Then the agent of "claudeAgent" runs its own models
      And the model picker of "claudeAgent" does not list "claude-opus-5-5-high"

  Rule: Credential health actions and request observability stay safe to show

    @mc @desktop @mobile @backlog-mobile
    Scenario: An account can be verified, refreshed and have its cooldown reset
      Given the CLIProxyAPI plugin runs the fake binary
      And the proxy has an unhealthy "claude" account "user@example.com" at auth index 4
      When the user verifies the account "user@example.com"
      Then the account "user@example.com" is verified
      When the user refreshes the account "user@example.com"
      And the user resets the cooldown for the account "user@example.com"
      Then the account "user@example.com" is healthy again
      And the page shows rich account health without credentials

    @mc @desktop @mobile @backlog-mobile
    Scenario: Recent requests expose useful KPIs but never upstream diagnostics
      Given the CLIProxyAPI plugin runs the fake binary
      And the proxy handed out a failed request with credentials in its diagnostics
      And the proxy reports 2 requests in flight
      When the page refreshes
      Then the page shows sanitized recent requests and their summary
      And the page never shows diagnostic credentials

  Rule: Routing and user config survive a managed proxy restart

    @mc @desktop @mobile @backlog-mobile
    Scenario: Choosing a routing strategy preserves it and the user's other config
      Given the CLIProxyAPI plugin runs the fake binary
      And the fake CLIProxyAPI holds custom user config
      When the user chooses the "fill-first" routing strategy
      Then the page shows the routing strategy "fill-first"
      When the user sets the CLIProxyAPI port to 18562
      Then the proxy config preserves user sections and the routing strategy "fill-first"

    @mc
    Scenario: A routing strategy is chosen on a proxy whose config has none yet
      Given the CLIProxyAPI plugin runs the fake binary
      When the user chooses the "fill-first" routing strategy
      Then the page shows the routing strategy "fill-first"

  Rule: The page shows the proxy and what it holds

    @desktop @mobile
    Scenario: The page shows the proxy, its accounts, usage, keys and log
      Given the CLIProxyAPI page with the proxy running and the "claude" account "user@example.com"
      Then the page shows the proxy running CLIProxyAPI 8.1.35
      And the page lists the account "user@example.com"
      And the page shows usage for "user@example.com"
      And the page shows the "claude" key "sk-a…mnop"
      And the page shows the log line "POST /v1/messages 200"

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The page updates the proxy to a newer release and offers the way back
      Given the CLIProxyAPI page with the proxy running and CLIProxyAPI "8.1.36" released
      Then the page says CLIProxyAPI "8.1.36" is out and offers to update to it
      When the user updates to the newer release on the page
      Then the page asked the MC to run CLIProxyAPI "8.1.36"
      And the page shows the proxy running CLIProxyAPI "8.1.36", not the tested release
      When the user goes back to the tested release on the page
      Then the page asked the MC to run CLIProxyAPI "8.1.35"
      And the page shows the proxy running CLIProxyAPI "8.1.35"

    @desktop @mobile @backlog-mobile
    Scenario: The page says why the proxy is not running
      Given the CLIProxyAPI page with the proxy "failed" saying "Port 18561 is in use by another program"
      Then the page says the proxy did not start, saying "Port 18561 is in use by another program"

    @desktop @mobile
    Scenario: The page says when it is connected to a proxy it did not start
      Given the CLIProxyAPI page connected to the proxy at "http://127.0.0.1:18317"
      Then the page says it is connected to the proxy at "http://127.0.0.1:18317"

    @desktop @mobile
    Scenario: The page says why a proxy gives no usage
      Given the CLIProxyAPI page with the proxy giving no usage, saying "usage statistics are off"
      Then the page says the proxy gives no usage, saying "usage statistics are off"

    @desktop @mobile
    Scenario: The page says why an instance of the plugin's was not added
      Given the CLIProxyAPI page with "Codex via CLIProxyAPI" not added, saying "a provider instance of the user's"
      Then the page shows "Codex via CLIProxyAPI" as not added, saying "a provider instance of the user's"

    @desktop @mobile
    Scenario: The page signs in by asking for the address the browser ended on
      Given the CLIProxyAPI page with the proxy running
      When the user signs in to Claude on the page
      Then the page shows the sign-in address and asks for the address the browser ended on
      When the user pastes "http://localhost:54545/callback?code=abc&state=st-1" on the page
      Then the page asked the MC to finish the sign-in with that address

    @desktop @mobile
    Scenario: The page says when the proxy refused the management key
      Given the CLIProxyAPI page with the proxy refusing the management key saying "invalid management key"
      Then the page says the proxy refused the management key "invalid management key"
      When the user retries on the page
      Then the page asked the MC to retry

    # The page's QML tests cover this (tst_CliProxyApiNarrow); the feature runners have no
    # step that narrows a plugin's page or sets its text size.
    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: A user who reads large text in little room can still use the whole page
      Given the CLIProxyAPI page with two machines paired
      When the user doubles the app's text size with only a phone's width to read in
      Then the user reads the page at that text size
      And the user can still choose a machine and ask for its state again
