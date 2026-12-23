# CLIProxyAPI

Runs [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) (MIT) on the
machine, or connects to one already running, and routes coding agents through it
so they use the accounts signed in to the proxy, taking turns, or the upstream
API keys given to it. Supports 7 provider families (**Claude**, **Codex**,
**Gemini**, **OpenCode**, **Pi**, **Kimi**, and **Qwen**), either as
standalone `<Provider> via CLIProxyAPI` instances in Settings › Providers or by
transparently taking over existing local providers via ephemeral runtime routes
(without mutating `settings.json` or creating duplicates). Its Ljos page signs
accounts in (browser OAuth, device flow, and remote callback), monitors
credential health and cooldowns, shows request/usage observability and charts,
the proxy's log, upstream API keys, and usage-limit hubs. CLIProxyAPI hubs the
user adds on the page are usage limit sources: their pooled accounts' limits
appear in Limits next to the machine's own providers, and a hub account's reset
credit is redeemed through the hub. How to use it is in
[docs/user/plugins.md](../../docs/user/plugins.md#cliproxyapi); what it does,
scenario by scenario, is in
[features/plugins/cliproxyapi.feature](../../features/plugins/cliproxyapi.feature).

It is an ordinary MC plugin and needs nothing from this repository but the plugin
API: copy the folder into an MC's `plugins` folder to install it.

## The package

- `plugin.json`: the `providers:configure` permission and why, the `execCalls`
  allowlist, the settings (run or connect, the binary, the port, the address and
  management key to connect to, and per-provider takeover / routing controls)
  and the page (`ui/CliProxyApiPage.ljos`).
- `mc/`: the MC part.
  - `cliproxyapi.ex` runs or connects, drains the proxy's management API on one
    timer into the topics, reconciles standalone instances and ephemeral local
    provider routes, and answers the page's calls.
  - `proxy.ex` runs `cli-proxy-api` through a Port: restarts it after a backoff
    (but not on a port another program holds), stops it by the OS pid it started
    (and one a dead MC left behind, by its pidfile), never by name.
  - `release.ex` is the tested release, 8.1.35, and the newer one the user chose
    on the page (kept in the data folder's `release` file): each downloaded for
    this machine once, checked against the release's checksums.
  - `instances.ex` defines the 7 provider families' standalone instances and
    ephemeral takeover routes (`env` / `prependLaunchArgs`), and reconciles
    their creation, suspension, and restoration.
  - `config.ex` snapshots and restores CLIProxyAPI v8 config sections
    (`routing.strategy`, upstream API keys, etc.) across restarts.
  - `oauth.ex` manages browser OAuth, device-code sign-in flows, polling,
    callback completion, and session cancellation across providers.
  - `requests.ex` drains CLIProxyAPI v8 `/observability/usage/queue` (and
    queries `/observability/requests/in-flight` for active requests), classifies
    failures, normalizes token/latency/cost/reasoning/tier fields, and computes
    live KPI summaries.
  - `usage.ex` sums the proxy's usage per day, account and model (including
    cached tokens and estimated cost), 30 days at most, and hands Usage one record
    per hour, account and model, each account named by its email or name as kept
    in `usage-labels.json`.
  - `hubs.ex` is the ledger of usage limit hubs and their keys, and adopts the
    hubs once configured in core settings on the first run. A key given as a
    secret reference (`addHub` with `{"provider", "reference"}`) stays in the MC's
    settings as written; its value is read through the host each time and never kept.
  - `usage_limits.ex` reads a hub's pooled accounts for Limits (usage through
    the hub's own `api-call`, mapped by the host like the provider's own) and
    redeems a Codex account's reset credit through the hub.
  - `models.ex` turns the ids the proxy serves (`GET /v1/models`) into the rows
    of the Claude and Codex pickers and the variables Claude's aliases follow.
  - `api.ex` is the HTTP client of the management API and of `/v1/models`.
- `ui/CliProxyApiPage.ljos`: the **CLIProxyAPI** page, loaded directly by the
  desktop shell (`Ljos.Components` and `Ljos.Charts`). The phone does not yet
  show it (its scenarios are `@backlog-mobile`).
- `test/tst_CliProxyApiPage.qml`: the page against a fake MC part; run via
  `mise run desktop:cli -- test`.

## What it keeps

All of it is in the plugin's data folder, never `~/.cli-proxy-api`:
`management.key` and `client.key`, `config.yaml` (bound to 127.0.0.1,
`allow-remote: false`, the auth dir below), `port` (the port it picked when the
settings name none), `auths/` (the accounts), `config-sections.json` and
`upstream-keys.json` (saved proxy routing/key config for its next start),
`claude/` (the Claude home its standalone instance runs with), the downloaded
release, `usage.json`, `providers.json` (the ledger of standalone instances and
suspended takeover entries), `hubs.json` (its usage limit hubs), and
`hub-keys/` (one management key per hub that has no secret reference). The keys, config and ledgers are
written `0600`.

## The port

Each MC on a machine runs a proxy of its own, so two MCs (a release and a dev one,
say) must not share a port. Without a port in the settings, the plugin picks one
that is free on 127.0.0.1 the first time it runs, keeps it in `port` and uses it from
then on; an install whose proxy already ran keeps the port in its `config.yaml`. If
another program takes that port later, the proxy fails to bind once and the plugin
picks a new one, and the instances and routes move with it. A port set in the settings
is the user's: if it is taken, the page says so and the proxy is not started again
until the port or the settings change, or the user retries.

## Provider instances & local takeover

- **Takeover mode (ephemeral runtime routes)**: When takeover is enabled for a
  provider family, the plugin registers an ephemeral route via
  `Host.provider_routes/3` targeting the existing local instance (injecting proxy
  env vars / launch args in memory only). `settings.json` is not modified, any
  duplicate standalone instance is suspended, and turning takeover off or
  stopping/disabling the plugin restores the local provider immediately.
- **Standalone mode**: Adds `<Provider> via CLIProxyAPI` instances for the
  supported families (Claude with an isolated `claude/` home, Codex with
  `-c model_provider=cliproxyapi` and `CLIPROXYAPI_API_KEY`, and OpenAI/Anthropic/
  Gemini-compatible routes for Gemini, OpenCode, Pi, Kimi, and Qwen).

The plugin puts an instance when it first adds it and again only when what it owns
changes (the port, the key, the address). A rename, a colour, switching it off and
variables of the user's own are kept. One the user deletes stays deleted until they
add it back from the page. Off or removed, the plugin's instances and ephemeral
routes leave cleanly; on again, they come back as configured. Instances on other
MCs of a cluster are not touched: each MC runs its own plugin.

The Claude and Codex instances, standalone or taken over, list the models the proxy
serves beside what their CLI does (`Host.provider_routes/3` `"putModels"`). Neither
CLI asks the proxy for them. The other providers keep their agent's own list.

## Signing in across the cluster or from another device

For browser OAuth flows whose `redirect_uri` targets `localhost`, HAL-C2 starts a
temporary loopback callback listener on every connected MC in the cluster
(`HalC2.OAuthCallback` via `Host.oauth_callback/3`). Opening the sign-in URL in a
browser on any machine in the cluster finishes sign-in automatically as soon as
the provider redirects back to `localhost`, forwarding the callback to the MC
running the proxy. The manual localhost callback URL field stays available as a
backup (for signing in from a phone or a machine outside the cluster, or when the
callback port is held by another program). Device-code sign-in flows are also
supported where the provider offers them.

## Topics

`status`, `accounts` (with any sign-in under way), `usage` (the last 7 days),
`requests` (recent v8 observability records and KPI summary), `keys` (masked),
`hubs` (without their keys) and `logs` (the last 100 lines). Each is published
only when it changed; the page asks `status` once and then follows them.
