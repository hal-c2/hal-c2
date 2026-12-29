# Usage and limits

## Understand your usage

**Usage** combines Codex, Claude Code, Grok Build, and OpenCode session history from your connected
environments. It shows token use, cache savings, model breakdowns, and estimated API-equivalent
cost. These estimates are not your subscription bill.

On the phone, open **Usage** from **More** on the home screen.

Totals depend on the history available on each server. Grok turns without a saved completed-turn
record are missing from the totals.

Usage includes each configured account's history, including disabled accounts. Custom homes follow
the account's home setting or its `CODEX_HOME`, `CLAUDE_CONFIG_DIR`, or `GROK_HOME` environment
variable. Use absolute paths or `~/` paths in the account's environment settings; relative
environment paths depend on each project's working directory and cannot be reliably discovered
by Usage. Accounts sharing a history directory count once. History in Claude's, Codex's or Grok's
default home still counts after you move the account to another home.

OpenCode's history counts while its plugin is on, compactions included. It is read from OpenCode's
data folder, or the one an account's environment names in `OPENCODE_DATA_DIR` or `XDG_DATA_HOME`.
History from OpenCode versions that kept no database is not read.

On desktop, use the environment dropdown to filter costs, tokens, and limits. All
environments are selected by default. The dropdown shows which environments are still scanning;
results appear as each one responds.

To leave a provider out of the totals and the limits, clear it in the row of providers under the
window, or in the terminal choose it where it is marked **shown**. The choice is remembered on
that device; choose the provider again to bring it back. One you use for the first time later is
shown.

If recent work is missing or a new model shows no cost, refresh to rescan session history and
update model pricing.

With the [CLIProxyAPI plugin](plugins.md#cliproxyapi) on, **Usage** also lists what the proxy
handed out, as its own row marked as not in the total. Agents that go through the proxy are
already counted from their own session history, and the proxy cannot say which agent sent a
request, so its tokens and cost never add to the totals, models or chart. Traffic only the proxy
sees, from a tool HAL-C2 does not read history for, shows in that row alone. Under the row, each
account the proxy pools is listed by its email or name with its requests and its share, the
most used first, so you can see which account carried the load.

Open a model in **Usage** to see its tokens by type, what a million of them cost, how much of its
input came from the cache, and its trend over the window. On desktop and in the terminal, a model
without a known price offers **Set price** there. **By day** (**Each day** in the terminal)
compares the providers day by day. Shown by cost, the page also splits the total by token type,
and by speed when you used Fast or Ultrafast. A cost known only as a total, such as one the agent
reported itself, is listed as **Not split**. Providers and models are ranked by what you view,
cost or tokens.

Figures marked **refreshing** are the last saved ones; the exact ones replace them once your
history has been read again.

## Set custom model prices

On desktop, open the environment dropdown on **Usage**, then choose **Model prices** to add,
edit, or reset a model's estimated price. **Apply to** starts with your current Usage filter;
choose all environments or select individual destinations. Enter the exact model ID and USD
rates per million input and output tokens. You can enter any model ID, including models
without public pricing.

Cache read and cache write rates are optional and use the input rate when blank. Enter `0` for
tokens that are free. Saved prices replace automatic pricing for all of that environment's
history and are shared with clients connected to it. When environments have different prices,
cells show **Mixed**. Edit rates directly in the table, then choose **Save changes** to apply all
edited rows. Untouched cells keep each environment's rate. Select one environment to inspect its
prices. **Reset to automatic** marks a model's override for removal when you save; you can undo
it before saving.

Each destination reports whether the change saved. Offline or unavailable environments are
marked **Not saved**. Reconnect them and choose **Retry failed saves** to finish the same change
without writing again to environments that already saved. Changes are not queued after you close
the dialog.

In the terminal, open **Model prices** from the command palette, or from the last row of
**Usage**. Besides your own prices it lists the models your usage has no price for. Rates you
enter wait until you choose **Save**, and leaving the page drops them.

Machines in one cluster share their prices, so a price saved to one also reaches the others.

## Count a model as another

To count a preview model's usage under the model it became, open **Model prices** in the terminal,
choose the model or **Add model**, and set **Count as**. You can also map it in the environment's
`settings.json` (`~/.config/hal-c2/elixir/settings.json`):

```json
{ "usageModelAliases": { "example-preview": "claude-opus-5-5" } }
```

Its tokens then show under that model, at that model's price. Remove the entry, or empty
**Count as**, to list it on its own again. A mapping that leads back to itself is ignored, and the
terminal does not save one.

## Count only some models

Set `usageModelFilter` in an environment's `settings.json` to limit what its totals count:

```json
{ "usageModelFilter": { "include": [{ "provider": "claude", "model": "claude-opus-5-5" }] } }
```

Use `exclude` to leave models out instead. `provider` is optional. Enter the model ID the history
names, before any mapping. A session that used several models counts only for the models kept.

## Track subscription limits

**Usage → Limits** pools every subscription account it can see per provider, so with several Codex
or Claude accounts across your environments and hubs you read one number per window rather than a
list. Each window card shows how much of the pool is left and a bar with one segment per account,
kept in the same column across windows. Accounts are ordered by their 5-hour reset, soonest
first, or by the first available window when no account reports a 5-hour limit. A gap means the
account does not report that window. When the provider reports reset times, the card also says
when the next reset lands and how much it hands back. The hatched
part of a segment is what that reset restores. Tap a segment or account row for the account's plan,
where it is signed in, and its reset time. Codex and Claude
accounts with banked reset credits show a ticket count and the **Use reset** action in the account
details. If HAL-C2 says the provider did not confirm a reset, check the limits first: using it again
repeats the same attempt and spends no second credit. Claude's credits are not available when HAL-C2
runs on macOS. On narrow screens, numbered rows below
the bar show each account's quota, countdown, and credits. Tap a row to open its details.

The same account signed in on more than one environment, or reported by a hub as well, counts once.
Filter with the environment dropdown to see what a single machine has.

In the terminal, each account's bar has a `|` where spending evenly over the window would have
left it. A bar that ends before the mark is being used up faster than it lasts. Bars take the
account's accent colour when it has one.

Opening Limits checks the selected connected environments automatically. Each client waits at
least five minutes between automatic checks of an environment, including after a failed check.
If a window still looks stale, refresh Limits to re-check every provider and hub.

Pick `/usage-limits` from the composer's command menu, or send it as a message, to check the
current model's limits without leaving the conversation. The result opens above the composer and
closes when you dismiss it or send your next message. It uses the same snapshot as **Usage → Limits**, so it does not run the agent or refresh
anything. The command is offered only for providers that appear under **Usage → Limits**.

OpenCode Go reports its session, weekly, and monthly allowance when OpenCode runs locally in
the environment. HAL-C2 cannot report limits for external OpenCode servers because their credentials
belong to the remote server. Cursor reports
its monthly allowance, including separate Auto and API usage, for the account you signed in with
(**Sign in with Cursor** or a `CURSOR_API_KEY`), as long as the instance uses Cursor's default API
endpoint. Without either, it uses a file-based Cursor CLI login or `CURSOR_AUTH_TOKEN`. Cursor's
default macOS keychain login does not report limits; on macOS, use `AGENT_CLI_CREDENTIAL_STORE=file`
when signing in and in the provider's environment to use a file-based login.

Grok reports the remaining subscription allowance and reset time for its current billing period
after signing in with `grok login`. Explicit `XAI_API_KEY` connections and custom authentication
or endpoint configurations do not report subscription limits.

API-key accounts may not report subscription limits. This also applies to Claude connections
using a proxy through `ANTHROPIC_AUTH_TOKEN`.

### Keep starting threads when the default runs out

Choose a fallback model and new threads start on it while your default model's provider is out of
usage; they go back to the default once its usage resets. A project's own model, or one you pick
for the thread, is never replaced. In the terminal client, run **Fallback model** from the command
palette to choose the model and its effort, or **None** to turn it off. The composer says when a new
thread is on the fallback: **Use …** starts that thread on the default anyway, and dismissing the
notice hides it until the default's usage resets.

## Pooled accounts from a hub

A plugin can report subscription limits for accounts this machine does not run
agents on. The [CLIProxyAPI plugin](plugins.md#cliproxyapi) does this for
CLIProxyAPI hubs: add a hub on its page and its accounts pool into Limits like
any other account, reset credits included.

## Subscription usage widget

Add **Subscription usage** from your iOS or Android widget gallery to see remaining Codex and
Claude quotas. Tap it to open **Usage → Limits**. On iOS, use **Edit Widget** to choose Session,
Weekly, or both for each provider. Reopen HAL-C2 to refresh expired readings.
