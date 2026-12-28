# OpenCode

Install and authenticate OpenCode on the machine running your environment, then
enable it in **Settings › Providers**. See [provider setup](./install.md#providers).
HAL-C2 requires OpenCode 1.14.19 or newer, including when you connect an existing
OpenCode server.

OpenCode runs as the `opencode` plugin, which ships with HAL-C2. Turning that
plugin off in Settings › Plugins takes OpenCode out of the model picker, and an instance you set up stays in Settings › Providers marked unavailable, its custom models kept. Threads that ran on OpenCode stay readable, and sending in one is refused
naming the missing provider until you turn the plugin back on or switch the
thread to another provider. Its instances keep their settings and server
password, so they come back as they were.

## Local or external server

Leave **Server URL** empty to let HAL-C2 start OpenCode locally. Each local server
listens only on this machine, with a password HAL-C2 makes for it; the password
setting and `OPENCODE_SERVER_PASSWORD` are not used for it.

To use an existing OpenCode server, set **Server URL** and its password in provider
settings. HAL-C2 uses only that configured password for an external server; it
does not forward a local `OPENCODE_SERVER_PASSWORD`. If connection or version checks
fail, check the URL, credentials, and OpenCode version, then refresh provider status.
The password is kept in the environment's secret store, not in the settings file;
settings show only that one is saved. Clear the field to remove it.

Updating OpenCode from HAL-C2 updates the CLI. A server you run on this machine keeps
its old version until you restart it, and HAL-C2 says so when the update is done.

After a lost connection, send another prompt to reconnect to the same OpenCode
session.

## Rewinding and forking on OpenCode 2

OpenCode 2 cannot cut a session at an earlier message. When you revert a thread, or
fork one from an earlier turn, HAL-C2 starts a new OpenCode session and gives it the
history you kept; the timeline shows that handoff. A fork from the latest turn copies
OpenCode's own session. Renaming a thread does not rename its session in OpenCode 2.

Threads you started on OpenCode 1 go on after an update to OpenCode 2. If OpenCode 2
does not have the old session, the thread continues in a new one with its history.

## Approvals

OpenCode follows the shared [permission modes](./permission-modes.md). **Auto** has
the same rules as **Supervised** because OpenCode has no AI approval reviewer.
Environment files such as `.env` and `.env.local` need approval in restricted
modes even though normal file reads do not; `.env.example` is allowed.

OpenCode 1 has no way to ask you for permission on behalf of its own subagents. In
**Full access** HAL-C2 grants such a request. In every other mode it refuses the request,
tells the subagent so, and shows a notice in the thread. To let subagents work outside the
project or read `.env` files there, allow it under `permission` in your OpenCode
configuration, or use OpenCode 2, which asks you.

**Allow for workspace** applies to matching requests in other OpenCode sessions
using the same workspace. It is broader than the current thread, especially on a
shared external server. Use **Allow once** for a single request. Denying an action
does not stop the whole turn.

## Refresh models, commands, and skills

After changing an OpenCode login or configuration, use **Refresh provider status**
in **Settings › Providers** for that environment. On mobile, use **Refresh models**
in the thread settings. Reconnecting also refreshes the catalog; periodic provider
health checks do not.

Credential changes are read on refresh. Native OpenCode configuration can remain
cached while the local helper is running. Let it sit for 30 seconds without model
refreshes or text-generation work, then refresh again to reload the files. Repeated
refreshes keep the helper alive. An external server may need its own reload or
restart before HAL-C2 can see configuration changes.

Existing threads keep their selected model and options even when it disappears
from the catalog. If OpenCode rejects that model, select an available one and retry.

## Usage limits

When OpenCode stops a turn because a model's quota, rate limit or plan ran out,
the thread shows a usage limit rather than a provider error. OpenCode does not
say when its own limits reset, so no wait is shown for them. A Claude plan used
through OpenCode shows its reset time when Claude names one.
