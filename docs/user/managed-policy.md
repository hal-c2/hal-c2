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
choosing another mode for a thread.
