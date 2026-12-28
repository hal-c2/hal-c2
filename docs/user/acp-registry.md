# ACP Registry

HAL-C2 can run coding agents from the official
[ACP Registry](https://agentclientprotocol.com/get-started/registry). Registry agents bring their
own models, tools, and sign-in, while HAL-C2 provides projects, threads, checkpoints, and task
delegation.

Registry agents run through the `acp-registry` plugin, which ships with HAL-C2
and is on by default. Turning that plugin off in Settings › Plugins takes every registry agent out of the model picker, and the agents you added stay in Settings › Providers marked unavailable. Threads that ran on one
stay readable, and sending in one is refused naming the missing provider until
you turn the plugin back on or switch the thread to another provider. The
agents you added keep their settings, so they come back as they were.

Google Antigravity is available through its official `antigravity-acp` Registry entry. Add it like
any other Registry agent; it does not need an Antigravity-specific HAL-C2 provider.

Kimi runs as Kimi Code. The Registry still lists Moonshot's archived Kimi CLI, so HAL-C2 installs a
pinned Kimi Code release in its place, checked against its SHA-256. Kimi Code keeps its sign-in in
`~/.kimi-code` (or `KIMI_CODE_HOME`), not Kimi CLI's `~/.kimi`, so an existing Kimi instance asks
you to sign in once more.

HAL-C2 prefers the current ACP v2 preview protocol and uses its richer messages, usage, plans,
configuration, compaction, and agent-terminal updates when the agent supports them. It also
negotiates ACP v1 for Registry agents that have not migrated yet, so agents such as Pi continue to
work through the same generic integration.

## Add an agent

1. Open **Settings › Providers**.
2. Select **Add provider**, then **Show more**, and search the ACP Registry.
3. Search for the agent and select **Add** on its result.
4. Confirm the name and instance ID, then complete the agent's sign-in step.

Search only shows agents that can run on the connected server. Registry agents are third-party
code; review an agent's source and license before adding it.

## Where agents run

Registry agents always run on the machine that hosts your HAL-C2 server. That stays true when you
connect from another device.

Agents install under `tools/<agent-id>/<version>/` in HAL-C2's
[cache directory](./install.md#where-hal-c2-keeps-its-files). HAL-C2 verifies SHA-256 when the Registry entry
provides one; entries without a checksum retain the Registry's HTTPS distribution guarantee.
Registry `npx` and `uvx` packages use HAL-C2-owned npm prefixes and Python tool directories at the exact
version published by the Registry. Their commands are available in a new server terminal for
sign-in and direct use. Removing an agent's last provider instance removes HAL-C2-managed binary files
but keeps package installs. To use an existing local binary, set **Executable override** explicitly.

## Signing in

Open the agent's account section in **Settings › Providers** on desktop. Choose
**Sign in** and, if the agent offers several methods, select one. For an installed, configured
provider, mobile also offers **Settings › Provider accounts**.

Browser sign-in shows the agent's URL and waits for you to open or copy it before telling the
agent to proceed. The page opens on your device, while the agent runs on the environment.
Terminal methods run in an in-app terminal on that environment. On mobile, send responses
through the terminal response field. HAL-C2 reconnects after terminal login and waits for the
agent to confirm sign-in before reporting success. You can cancel or retry an expired attempt.

Browser and terminal sign-in leave credentials in the agent's own store. Agents that use API keys
through environment variables still take those keys in the instance's environment settings.
A configured environment or agent home applies to both sign-in and chat.

If the agent advertises logout, choose **Sign out**. Changing a shared agent login stops running
threads for instances of that same agent on the environment. Thread history and workspace files
are kept. ACP does not describe account isolation, so adding another instance does not guarantee
a separate account; use the agent's own configuration to isolate accounts when supported.

If an agent cannot complete its advertised flow remotely, its CLI remains available on the
server. For example, Codex supports `codex login --device-auth`, and Grok Build supports
`grok login --device-auth`.

## Models and options

The model picker lists the models the agent reports. If the agent reports none, or hides some, add
your own model IDs under **Custom models** in the instance settings.

Other settings the agent offers, such as reasoning effort or approval mode, appear in the
composer's model options menu like they do for built-in providers. Agents with their own plan and
build modes follow HAL-C2's Plan and Build toggle. Models and options that change while an agent
is running update the picker without waiting for another provider probe.

## Commands and skills

Slash commands the agent provides appear under **Provider** in the `/` menu while a session is
running. Commands the agent names with a `$` prefix appear in HAL-C2's `$` skill menu instead.

## Native sessions

When an agent advertises ACP session listing and import support, expand its provider card,
choose a project, and select **List sessions**. Importing one creates a deterministic HAL-C2 thread
backed by that native session. Importing the same agent session again returns the existing thread,
including when another client performs the import.

The thread keeps the native session's title and last-update value as provider metadata without
overwriting a title you set in HAL-C2. Agents that report ACP context usage drive the composer's
context meter and cumulative cost metadata. Text resources and links render as assistant output;
binary resources, images, and audio that HAL-C2 cannot render yet appear as explicit placeholders
instead of disappearing.

## Permissions and terminals

Registry agents follow the thread's approval mode at the HAL-C2 client boundary: full-access threads
approve mediated permission requests automatically, while approval-required threads keep asking.
For ACP v1 agents, HAL-C2 can mediate the file and terminal requests they send through the client. ACP
v2 terminals are instead owned by the agent; HAL-C2 displays their command, output, and exit state when
the agent publishes them, but does not execute or control those terminals.

ACP does not let HAL-C2 confine tools the agent executes inside its own process. An agent may run
provider-owned commands or file operations without passing through HAL-C2's handlers, so an ACP thread
does not provide the same native sandbox guarantee as Codex. Use the agent's own sandbox and
permission controls when that distinction matters.

Registry agents can schedule work and use HAL-C2's MCP tools. Child-task presentation depends on what
the agent exposes: ACP has no portable native subagent-lineage contract, so richer delegation views
remain agent-specific.

Kimi's own subagents show in **Agents** while they run, with their thinking, commands and answer,
read from the session records Kimi Code keeps under `~/.kimi-code` (or `KIMI_CODE_HOME`). You can
watch them but not message or stop them.

## Checkpoints

Checkpoint rollback restores your files as usual. ACP agents cannot rewind their own conversation,
so the next turn after a rollback starts a fresh agent session that no longer remembers the
conversation from before the checkpoint.

Registry instances are not used for HAL-C2's app-owned text generation, such as thread titles, commit
messages, branch names, or pull request descriptions. Configure a text-generation-capable provider
for those actions.

## Advanced configuration

- **Executable override** runs an existing local executable instead of the managed distribution,
  keeping the registry-declared arguments and environment.
- **Authentication method** picks a specific method when the agent advertises more than one.
- **Custom models** adds model IDs the agent does not report.
