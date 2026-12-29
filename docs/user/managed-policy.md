# Managed policy

An administrator can set HAL-C2's settings for everyone who uses a machine, as a default or
locked. The policy holds for the HAL-C2 server (the MC) on that machine, whichever client or
agent connects to it. A client on another machine is not covered by this one's policy.

## Deploy a policy

Write a file only an administrator can change:

| System  | File                                              |
| ------- | ------------------------------------------------- |
| Linux   | `/etc/hal-c2/policy.json`                         |
| macOS   | `/Library/Application Support/HAL-C2/policy.json` |
| Windows | `C:\Program Files\HAL-C2\policy.json`             |

```json
{
  "schemaVersion": 1,
  "organization": "Acme",
  "supportUrl": "https://help.acme.example",
  "settings": {
    "defaultRuntimeMode": { "value": "approval-required", "locked": true },
    "enableAgentBrowserAccess": { "value": false, "locked": false }
  }
}
```

A setting with `"locked": false` is a default: it holds until the user chooses something else.
A locked one cannot be changed, for a project either. The user's own choices are kept, and come
back when the policy is removed.

On Linux and macOS the file and its folder must belong to root, and no one else may be able to
write to them.

A device management tool can deploy the same policy through the system instead: as a
configuration profile for `io.github.halc2` on macOS, or as JSON in the text value `Policy` of
`HKLM\SOFTWARE\Policies\HAL-C2` on Windows. Use one or the other: a machine with both refuses
to start.

## When it takes effect

The MC reads the policy when it starts, so restart it after a change
([`<mc> restart`](./background-service.md)). An update that does not restart the MC does not
read it either.

If the policy has a mistake, or a key or setting this version of HAL-C2 does not know, the MC
does not start, and its log says which one. That way a policy is never half enforced.

## Settings a policy can set

| Setting                                                                                      | Values                                                          |
| -------------------------------------------------------------------------------------------- | --------------------------------------------------------------- |
| `defaultRuntimeMode`: the [permission mode](./permission-modes.md) new threads start with    | `approval-required`, `auto-accept-edits`, `auto`, `full-access` |
| `agentSandbox`                                                                               | `off`, `os`, `microvm`                                          |
| `enableAgentBrowserAccess`                                                                   | `true`, `false`                                                 |
| `nativeSubagents`                                                                            | `provider`, `hal-c2`                                            |
| `defaultAutoPull`                                                                            | `true`, `false`                                                 |
| `worktreeSubmodules`                                                                         | `recursive`, `top-level`, `none`                                |
| `enableProviderUpdateChecks`, `continueThreadsAfterServerUpdate`, `keepAwakeWhileAgentsWork` | `true`, `false`                                                 |
| `autoResumeLimitedThreads`, `snoozeLimitedThreads`, `pullRequestWakesEnabled`                | `true`, `false`                                                 |
| `sidebarAutoSettleAfterDays`                                                                 | `1` to `90`, or `null` for never                                |
| `sidebarAutoSettleOnMerge`, `sidebarAutoSettleKeepPullRequests`                              | `true`, `false`                                                 |
| `responseStreamingMode`                                                                      | `turn`, `paragraph`                                             |
| `threadTitleInstructions`                                                                    | a text                                                          |

Locking `defaultRuntimeMode` fixes what new threads start with. It does not stop a user from
choosing another mode for a thread. To stop that, limit the permission.

## Limit what agents may do

`limits` goes beside `settings` in the policy:

```json
{
  "schemaVersion": 1,
  "organization": "Acme",
  "settings": {},
  "limits": {
    "maxRuntimeMode": "auto-accept-edits",
    "providers": {
      "allowedDrivers": ["codex", "claudeAgent"],
      "instances": {
        "claudeAgent": {
          "locked": true,
          "binaryPath": "/opt/acme/bin/claude",
          "environment": [{ "name": "ANTHROPIC_BASE_URL", "value": "https://ai.acme.example" }]
        }
      }
    }
  }
}
```

Everyone who uses the machine can read the policy, so put no passwords or keys in it.

### The most permission a thread may have

`maxRuntimeMode` is the highest [permission mode](./permission-modes.md) a thread may run in.
From least to most: `approval-required`, `auto-accept-edits`, `auto`, `full-access`. It holds
for every turn, whoever starts it: a user, another agent, a scheduled task, a flow or a plugin.

- New threads start in the highest allowed mode when the user's default is above it. Asking for
  more is refused.
- A thread already above the limit keeps its mode and its queued messages, but starts nothing
  until someone switches it down.
- Providers start only as the policy says, or as HAL-C2 does by default. The user's own program
  path, launch arguments, config folder and environment variables for a provider are not used,
  and a project's environment (`.envrc`, mise) is not loaded. That includes API keys kept as
  variables. Any `maxRuntimeMode` does this, `full-access` too.
- Codex makes images only from `auto-accept-edits` up, and Grok only in `full-access`, since that
  is what each needs for it.

### The providers

`allowedDrivers` lists the only providers that may be used: `codex`, `claudeAgent`, `cursor`,
`grok`, `opencode`, `antigravity`, `pi`, `muse` and `acpRegistry` (agents from the
[ACP registry](./acp-registry.md)). The others can't be added or turned on, and ones already set
up stay off. They keep their settings and come back when the policy allows them.

`instances` sets how a provider is started, with any of `binaryPath`, `launchArgs` and
`environment`. With `"locked": true` it goes over the user's own settings, and what would lead
around it is closed: another endpoint for Cursor, a running server for OpenCode, HAL-C2's own
Codex. With `"locked": false` it is used where the user set nothing, unless there is a
`maxRuntimeMode`, which leaves the user no say. Cursor has no program of its own to set, so a
`binaryPath` there is a mistake in the policy.

To send a provider through your gateway, lock the variable it reads its address from, as above.
Codex reads its address from its configuration, so lock its `launchArgs` instead, for example
`-c model_providers.acme.base_url=… -c model_provider=acme`.

### Webhooks, browser cookies and traces

Each of these is off with `false` in `limits`:

- `webhookTasks`: no [scheduled task](./flows.md) can be made to run on a webhook, or
  turned on. A request to one set up earlier is answered 403 and runs nothing, and requests it had
  grouped but not run yet are dropped. The task and its URL stay, and work again when the policy
  allows them.
- `browserCookieImport`: no cookies are imported from a browser on the machine. Cookies imported
  earlier stay until the user removes them.
- `telemetry`: HAL-C2 sends its makers no telemetry, so this stops the traces a user exports to a
  collector of their own, from the Observability plugin or from a flow.

### Only this machine's clients

`"clients": ["desktop"]` lets only clients on the same machine connect: the desktop app and the
terminal client. `"clients": ["desktop", "remote"]` is the same as leaving it out.

- The MC listens on this machine only, whatever its settings say, and refuses what Tailscale or
  another proxy on the machine passes on to it. That includes webhook requests and published pages.
- No pairing links are made, from a client or the command line.
- The machine leaves its [cluster](./remote-access.md#cluster-your-machines) while the policy holds, since the other
  machines' clients would reach it that way. It is back in it once the policy goes.
- Every device paired earlier is unpaired when the MC starts, and so is every session made on the
  command line. **This is not undone when the policy goes: each device has to pair again.**
- On Docker Desktop, code reviews that run in an OpenShell sandbox cannot report back.

Someone who can sign in to the machine, over SSH for example, is on the machine.

### Updates

```json
"updates": { "mode": "auto", "allowNightly": false }
```

With `"mode": "off"` the MC offers no update of itself and refuses one a client asks for. With
`"allowNightly": false` it takes only stable releases. `mode` is `auto` or `off`, and has to be
there.

This holds for the MC. The desktop app does not follow it yet: it still looks for updates of its
own, and offers its nightly channel. Someone who downloads a release and runs its installer is not
stopped either.

### What a limit does not cover

The limit is the mode HAL-C2 asks the provider for. It is not a sandbox; use `agentSandbox` for
one. These stay open:

- Each provider still reads its own configuration on the machine: Claude's allow rules, Codex's
  `config.toml`, the agents OpenCode defines. Use the provider's own managed settings for those.
- Variables in the environment the MC itself is started with still reach providers, unless the
  policy sets the same ones. For Claude, that includes the ones that send it to another cloud,
  such as `CLAUDE_CODE_USE_BEDROCK`.
- Under a limit, users still choose which agent runs from the ACP registry, and such an agent may
  remember what it was allowed before. Leave `acpRegistry` out of `allowedDrivers` to stop them.
- Provider programs people run in a terminal themselves are not covered.
- `telemetry` does not reach what a provider's own program sends its maker, or what a plugin sends
  by means of its own.
