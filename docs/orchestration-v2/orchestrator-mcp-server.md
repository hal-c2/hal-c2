# Orchestrator MCP Server

## Purpose

HAL-C2 exposes orchestration through its app-owned MCP endpoint. A provider
agent can use this endpoint to:

- create an app-owned sub-agent on any supported provider instance;
- wait for or poll the sub-agent's durable result;
- cancel an active delegated task; and
- create one or more ordinary top-level HAL-C2 threads;
- list and incrementally read threads;
- rename threads, regenerate titles, and link or unlink pull requests;
- send or steer follow-up messages; and
- wait for or interrupt ordinary thread runs.

These are HAL-C2 orchestration operations, not provider-native sub-agent APIs.
Delegated tasks always create a HAL-C2 child thread and run. The child receives
only the supplied task prompt, plus an optional role instruction supplied in
the same tool call. Parent conversation history is not copied into the child.

The tools are thin over the same commands the clients send.
[`HalC2.Mcp.Tools`](../../apps/server-ex/lib/hal_c2/mcp/tools.ex) and its area modules own
thread lookup and access, listing, send-mode selection, wait polling, and interrupt selection, and
call [`HalC2.Orchestration`](../../apps/server-ex/lib/hal_c2/orchestration.ex) for the commands
themselves. [`HalC2.Mcp`](../../apps/server-ex/lib/hal_c2/mcp.ex) only authenticates, routes the
JSON-RPC request, and shapes the response.

## Transport And Authentication

The tools are served at `POST /mcp` on the MC, as JSON-RPC over HTTP (MCP's streamable HTTP
transport, answered with plain JSON):

```text
http://127.0.0.1:<server-port>/mcp
```

The provider-visible server key is `hal-c2`. A client that sent `initialize` sends
`mcp-protocol-version: 2025-06-18` on its follow-up requests. A client on MCP 2026-07-28 sends no
`initialize`: each request names its version in `_meta` and in the headers.

When a provider session opens, `HalC2.Mcp.for_agent/2` hands the runtime a bearer credential for
the HAL-C2 thread and the concrete provider instance, so every tool call acts as the thread that
made it. The credential lives in memory only and is not persisted in orchestration state. It lapses
after a day without MCP traffic unless the thread has a run in progress, and is revoked when the
thread's provider session stops. A project turns the whole server off for its threads with
`enableAgentBrowserAccess` in its settings overrides, and then the runtime gets no server.

The tools check what the caller may touch, not a credential capability, and `reach/3` in
`HalC2.Mcp.Tools` is the one place that says which threads those are. A caller reaches every
project's threads, except that an agent outside any thread that was given a project, and a plugin's
sandboxed agent, stay in theirs, and that a plugin's run or review is changed only from its own
project. Changing another thread needs a caller that is itself running, with modes at least as broad
as the target's.

## Provider Injection

Each runtime projects the same authenticated endpoint into its provider's native MCP
configuration. The token never reaches logs or diagnostics.

- **Codex** gets `mcp_servers.hal-c2` (`url` and `http_headers`) in the config of its thread
  parameters ([`Codex.ThreadRuntime`](../../apps/server-ex/lib/hal_c2/codex/thread_runtime.ex)).
- **Claude** gets an HTTP server over stdin (the `mcp_set_servers` control request), never in a
  file or argument: the shell commands, hooks and local MCP servers Claude runs share its
  environment and can read what it can. `mcp__hal-c2` goes in `--allowedTools` and the shared
  instructions (`priv/mcp_instructions.md`) are appended to its system prompt
  ([`Claude.Protocol`](../../apps/server-ex/lib/hal_c2/claude/protocol.ex)). The first prompt
  waits for Claude's answer; a server Claude refuses leaves the session without HAL-C2's tools
  ([`Claude.Session`](../../apps/server-ex/lib/hal_c2/claude/session.ex)).
- **ACP agents** (Grok, OpenCode, Antigravity, registry agents) get it in the `mcpServers` field of
  `session/new`, `session/load` and `session/fork`, and only when the agent advertises HTTP MCP
  support ([`Acp.ThreadRuntime`](../../apps/server-ex/lib/hal_c2/acp/thread_runtime.ex)).
  ACP does not define native subagents or active steering, so these providers use
  orchestrator-owned child threads, and steering is cancel-and-restart.
- **Pi** has no MCP client. When a credential exists, `HalC2.Pi.launch/2` writes the HAL-C2 bridge
  extension ([`priv/pi/hal-c2-mcp-extension.ts`](../../apps/server-ex/priv/pi/hal-c2-mcp-extension.ts))
  into the cache directory and starts `pi --mode rpc --extension <cache>/pi-hal-c2-mcp-extension.ts`
  with `HAL_C2_MCP_URL` and `HAL_C2_MCP_BEARER_TOKEN` in its environment. The extension lists the
  endpoint's tools and registers each with `pi.registerTool` under a `mcp__hal-c2__` namespace
  (`mcp__hal-c2__delegate_task` and the rest), calling the original tool name over HTTP.

Pi keeps ownership of native extension discovery. HAL-C2 does not replace Pi's `subagent` tool.
Durable delegation goes through the namespaced `delegate_task` tool and the shared child-thread
lifecycle.

## Provider Support

Capability discovery reports every registered provider instance and marks the ones that cannot run
a child task unavailable, with a model-visible reason such as disabled, missing executable, or
missing authentication. This keeps provider selection visible to the model without allowing a
request that cannot run.

## Tool Surface

This page describes the orchestration tools. Each tool's description and input schema are in
[`priv/mcp_tools.json`](../../apps/server-ex/priv/mcp_tools.json), which is the source; the full set
the MC advertises is there and in
[`priv/mcp_mc_tools.json`](../../apps/server-ex/priv/mcp_mc_tools.json). Only the tools `HalC2.Mcp.Tools`
implements are listed to agents.

### `orchestrator_capabilities`

Returns:

- the inherited provider instance and model;
- the parent runtime and interaction modes;
- registered provider instances and advertised models;
- whether each provider can run a child task; and
- feature flags for polling, cancellation, and batch thread creation.

A provider with more than 25 models lists its first 8 current ones in the user's order, plus
favourites, custom models and the caller's own; the counts say how many were left out, and any
model of the catalog can still be delegated to.

Unavailable providers include model-visible constraints such as disabled state, missing executable, or missing authentication.

### `delegate_task`

Creates a HAL-C2-owned child thread and immediately dispatches the supplied task
prompt.

Provider, model, runtime mode, and interaction mode inherit from the parent
when omitted. A driver-only target inherits the parent's provider instance
when it can run child tasks, and otherwise selects an available instance of
that driver; an explicit `providerInstanceId` is honored exactly and fails
when unavailable. Selecting a different provider without a model uses that
provider's first advertised model.

`workspace` picks the child's checkout: the caller's (the default), the
project root, a new worktree cut from the caller's branch, or an existing
worktree of the project. Anything but the caller's own checkout needs a
full-access caller in default mode, as `hal_c2_thread_launch` does, and is
refused before anything is created, so a task never falls back to the caller's
checkout. An existing worktree another of the caller's tasks still works in is
refused with `worktree_in_use`: two agents in one checkout undo each other's
changes. A child whose worktree cannot be prepared ends its task with why, and a
task that ends failed stops its child's provider.

Delegation requires an active parent run owned by the MCP credential's
provider session. The request becomes the
`delegated_task.request` command. A provider's own subagent shares its thread's
credential, and nothing can wake it when a child ends, so its call is refused where
the MC can tell it from the thread's own: Claude names the tool call behind each MCP
call, and Codex names the thread that started the calling one. The other providers
send nothing that tells the two apart.

`mode: "async"` returns the current durable state immediately.
`mode: "wait"` waits for the task result, including nested work and completion follow-ups, or until
the timeout expires, capped at the caller's `maxWaitMs` (in
`orchestrator_capabilities`): an hour on Claude and Codex, whose MCP tool
timeout the MC raises past it, and 55 s on the ACP providers, whose clients give
up on a tool call after 60 s. A wait timeout does not cancel the child; the result sets
`waitTimedOut: true`, and the caller can continue with `task_status`. The result is assembled in
[`delegation.ex`](../../apps/server-ex/lib/hal_c2/orchestration/delegation.ex).

### `task_status`

Reads a delegated task from the parent thread's durable projection. A task ID
from another parent thread is rejected. `childRunId` identifies the original
run. A task ends only once its child is quiet: no run active or queued and no
background work owed (the child's sidebar Waiting pill), so a turn that left a
command or task running is not its end. Nor is one a usage limit stopped, while its
resume at the reset is armed (by the settings or the user): the task reports the
resumed run's end, and ends with the limit once nothing resumes it. `status` is
`queued` while a follow-up waits behind another turn of the child. `workState` is `preparing` while the
child's first turn waits on its workspace, with `preparation` naming the stage and
since when, `working` while the child has a run, `waiting_for_children` while it
has none but still owes work, `waiting_for_usage_limit` while it waits for its limit
to reset, with `resumesAt` saying when it goes on, `result_available` once the task ended, and
`interrupted` when its child stopped before it finished, whose `summary` is then
the child's last words rather than an answer. Reading an ended task acknowledges
its result, so it does not wake the caller again. `hasPendingChildRuns` reports whether the
child thread still has queued or executing runs. The task's `summary` is its
published result: the child's last answer in a run that was not rolled back. The fields are
assembled in [`delegation.ex`](../../apps/server-ex/lib/hal_c2/orchestration/delegation.ex).

### `task_cancel`

Cancels what the child thread has queued, including messages a user sent it, then
interrupts the currently active task run through the normal `run.interrupt` command. A follow-up still queued behind
another turn is only taken out of the queue. Native background work between turns currently has no interruptible run. A task that already ended is refused with `task_not_cancellable`. It accepts an
optional cancellation reason. A child the interrupt did not stop keeps working, and `interruptFailed` says
why. Use `hal_c2_thread_interrupt` to interrupt a later follow-up run.

### `create_threads`

Creates between one and twenty ordinary top-level HAL-C2 threads.

Each entry independently resolves provider, model, and modes. The new threads
inherit the parent's project, branch, and worktree path, but they have no
sub-agent lineage. Entries with a prompt immediately dispatch a run; entries
without a prompt remain idle.

### `hal_c2_thread_launch`

Launches one ordinary top-level thread through the app's launch service. Use an
explicit `workspaceStrategy` to create a new worktree (`worktree` with `baseRef`),
attach an existing checkout (`existing_worktree` with `worktreePath`), or use the
project root (`root`, also the default). The thread is bound to that workspace
before the agent starts. Creating a worktree in the task prompt does not update
this binding.

Pass the task in `message`. Project, model, and modes inherit when omitted;
workspace does not. For stacked PRs, use the parent branch as `baseRef` with
`startFromOrigin: false`. Launch requires a full-access/default caller and has
no retry key, so inspect existing threads after a failed or lost response before
launching again. `create_threads` remains the batch option for a shared checkout.

### `hal_c2_thread_list`

Lists durable thread shells newest first: the calling thread's project, or
every project on the MC with `allProjects`, each item naming its project.
Callers can filter by title, run status, settled and snoozed state, and whether
app-owned sub-agent threads are included. Results are bounded and
offset-paginated. Deleted threads are never exposed.

Like upstream, the project is the list's default, not an access limit: whatever
an all-projects list returns can be read, messaged, interrupted and organized
under the rules above. Moving a thread to another machine stays in the calling
project.

### `hal_c2_thread_read`

Reads a thread's durable state, recent runs, and visible timeline, from any
project on the MC. The default `messages` view returns user messages, assistant
messages, and proposed plans. The `activity` view also returns summarized tool,
reasoning, checkpoint, handoff, and runtime-request items. Large item text is
bounded and reports whether it was truncated. `afterPosition` and
`nextPosition` support incremental reads.

Thread and message results include required `createdBy` and `creationSource`
provenance. MCP-created threads and user-role messages use `createdBy: "agent"`
and `creationSource: "mcp"`; provider output uses `creationSource: "provider"`.
Actor and ingress are separate so agent-authored user-role messages remain
distinguishable from human-authored messages.

### `hal_c2_thread_update`

Updates metadata for the calling thread or another thread on the MC.
The typed actions are `rename`, `regenerate_title`, `link_pull_request`, and
`unlink_pull_request`; the last two act on the calling thread only, as the pull
request tools do. A link input supplies the repository, number, and URL; the
server records the thread's project ID. Branch and workspace changes
are outside this tool.

The result includes the command ID and durable event sequence together with the
resultant title, title-regeneration marker, and linked pull request. Reusing a
`clientRequestId` for the same action and thread replays the same command
receipt. Thread list and read results expose the linked pull request, and thread
detail also exposes an in-flight title regeneration.

### `hal_c2_thread_send`

Sends a message to an ordinary or delegated thread of any project on the MC:

- `auto` starts an idle thread, steers a fully active turn, or queues behind a
  turn that is not yet steerable;
- `queue` creates a separate follow-up run after active work;
- `steer` requires a steerable active provider turn; and
- `restart` requires an active provider turn and uses the orchestrator's
  interrupt-and-restart path.

The target runtime and interaction modes may not be broader than the caller's.
Stable command and message IDs are derived from `clientRequestId` for
idempotent retries.

### `hal_c2_thread_wait`

Waits for a selected run to become `completed`, `failed`, `cancelled`,
`interrupted`, or `rolled_back`. Without `runId`, it follows the thread's latest
run; an idle thread returns immediately. A thread whose turn ended while
background work holds it Working (work marked with `hal_c2_background_wait`, or a
subagent) is not idle: the wait lasts until that work ends and the turn its end
wakes finishes, so it never answers with the interim reply in between. A timeout
reports the latest durable status (`waiting` while such work holds the thread)
and does not cancel work.

### `hal_c2_thread_interrupt`

Interrupts a selected active run through the normal `run.interrupt` command.
Without `runId`, it selects the newest interruptible run. A terminal run is
returned unchanged, and a thread with no active provider turn returns
`no_active_run`.

### `hal_c2_background_wait`

Marks the caller's own background commands and monitors as work it waits on
(`waiting: false` clears the mark). Only marked ones, plus subagents and other
background tasks, hold a finished thread Working (the row's
`pendingBackgroundTasks`; `runningBackgroundTasks` lists all of it). Unmarked
work still keeps the provider process and the thread's files alive. Only
adapters that implement `await_background/3` support it (Claude, and OpenCode 2
for the commands it moved to the background); the rest return `invalid_request`.

## Delegated Task Lifecycle

The MCP server is a command ingress. It does not call provider runtimes directly.

```text
provider model
  -> MCP tools/call delegate_task
  -> authenticated HalC2.Mcp, HalC2.Mcp.Tools
  -> HalC2.Orchestration.Delegation
  -> delegated_task.request command
  -> child thread + child run
  -> parent app_owned subagent projection
  -> parent/child execution nodes
  -> consumed subagent_spawn context transfer
  -> normal provider turn and runtime ingestion
  -> child run reaches a terminal state
  -> parent subagent/node/turn item finalized
  -> consumed subagent_result context transfer
  -> wait result or later task_status result
```

The child thread has lineage relationship `subagent` and points back to the
parent node. The parent gets an `app_owned` sub-agent projection and a
sub-agent turn item so the existing debug UI can render progress.

Terminal provider events trigger finalization. The event stream first replays
persisted events and then follows live events, so finalization also runs after
a server restart. An existing `subagent_result` transfer makes finalization
idempotent.

A failed run exposes its provider error before any progress text. Successful
results use the latest assistant content from the final work turn.

## Policy And Idempotency

- A child runtime mode may stay equal to or become narrower than the parent
  mode. It may not escalate privileges.
- A child interaction mode may stay equal to or narrow from `default` to
  `plan`. It may not escalate from `plan` to `default`.
- General thread management reaches every project's threads. Each write
  enforces the same runtime and interaction privilege ceiling as child creation.
- Provider instances must be enabled, installed, available, authenticated, and
  backed by a runtime.
- A requested model must be advertised by the selected provider when the
  provider publishes a model list.
- `clientRequestId` derives stable command, thread, and message IDs within the
  provider session. Retrying the same call returns the same durable work.
- Calls without `clientRequestId` receive a generated request key and create
  new work.

Expected denials use the typed `OrchestratorMcpFailure` result:

```text
capability_denied
parent_not_active
provider_unavailable
model_unavailable
runtime_mode_escalation_denied
interaction_mode_escalation_denied
task_not_found
task_not_cancellable
thread_not_found
run_not_found
thread_not_sendable
thread_not_interruptible
invalid_request
orchestration_error
```

A plugin's tool failure also names the plugin in `plugin`. Its `code` and `details`
are the plugin's own when it returned a structured error (`HalC2.Plugins.McpToolPack`),
and `plugin_failed` when it crashed or returned anything else, so a plugin's codes are
never mistaken for HAL-C2's.

## Code Ownership

- Tool schemas and instructions: `apps/server-ex/priv/mcp_tools.json`,
  `mcp_mc_tools.json` and `mcp_instructions.md`
- HTTP endpoint, credentials and routing: `apps/server-ex/lib/hal_c2/mcp.ex`
- Tool handlers: `apps/server-ex/lib/hal_c2/mcp/tools.ex` and `mcp/tools/`
- Provider injection: the runtimes' `thread_runtime.ex` (`codex/`, `claude/`, `acp/`, `pi/`)
- Delegated tasks, command and finalization: `apps/server-ex/lib/hal_c2/orchestration/delegation.ex`

## Verification

The MC's ExUnit tests (`apps/server-ex/test/hal_c2/mcp_test.exs`) call the real endpoint with real
credentials against the real store, with deterministic provider runtimes. The delegation behaviour
is a scenario in `features/mc/orchestration/delegation.feature`; the MCP server's own is under
`features/mc/orchestration/`.
