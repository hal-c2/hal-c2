# Memory

Memory every agent shares, whatever its provider: entities (people, services,
conventions, decisions), the relations between them and observations about them.
Agents of every provider reach it through six tools in HAL-C2's MCP server. Each
fact keeps the thread, provider and model that wrote it, when, and how far to
trust it. How to use it is in [docs/user/memory.md](../../docs/user/memory.md);
what it does, scenario by scenario, is in
[features/plugins/memory.feature](../../features/plugins/memory.feature).

It is an ordinary MC plugin and needs nothing from this repository but the
plugin API: copy the folder into an MC's `plugins` folder to install it.

## The package

- `plugin.json`: the name, description, the permissions it asks for and why,
  the page it adds, the shipped `Remember from turns` flow, and the four flow
  node types it contributes.
- `mc/memory.ex`: the MC part. It offers the agent tools, follows turns
  synchronously (`observe/2` + `Host.await_feed/2`), decides whether a write is
  kept or waits for review, keeps the graph on disk and publishes the `memory`
  topic the page follows.
- `mc/graph.ex`: the graph and its proposals as plain functions: validating
  writes, applying them, search, open and read.
- `mc/guard.ex`: secrets redacted, the tools that bring outside content in, and
  the key of a project's memory.
- `mc/nodes.ex`: the plugin's flow node types (`memory.extract`, `memory.save`,
  `memory.search`, `memory.read`).
- `flows/memory.json`: the shipped `Remember from turns` flow
  (`trigger.turn` → `memory.extract` → `proposal` → `memory.save`), installed
  turned off by default.
- `ui/MemoryPage.qml`: the **Memory** page. `test/tst_MemoryPage.qml` runs it
  against a fake MC part.

## The tools

`memory_search`, `memory_open` (entities by name, with their relations),
`memory_read` (an outline of at most 200 entities, with as many of each one's
newest observations as asked, up to 20), `memory_create` (entities, relations,
and observations of entities that exist), `memory_add_observations` and
`memory_delete`. Each takes a `scope`, `user` or `project`, and reads both when
it is left out; writes go to the project's memory unless they say `user`. Every
call is bounded: 20 search hits, 20 entities opened across both scopes, 50 entries
in each list written (entities, relations, each entity's observations),
2,000 characters an observation, 200 observations an entity, 2,000 entities
and 5,000 relations a scope.

## The shipped flow and flow nodes

The plugin ships `flows/memory.json` (`plugin:memory:memory`, **Remember from
turns**), installed turned off by default so existing setups are unchanged until
a user enables it. It wires `trigger.turn` → `memory.extract` → core `proposal`
→ `memory.save`:

- `memory.extract` (transform, branching): checks the plugin's synchronous taint
  guard for the thread's finished run (a run of a conversation the plugin no
  longer follows is skipped), extracts explicit candidate entities/observations
  from completed turn text, redacts each marked line whole before splitting it,
  and emits `candidate` (or `skipped` on tainted, unfollowed, non-completed or
  empty turns so downstream nodes are skipped cleanly). With no text wired it
  reads the run's answer itself, so the shipped flow's trigger keeps no turn
  text in the run (`includeText: false`). The candidate holds only the
  observations its summary shows within the proposal's 2 KiB.
- `memory.save` (effect): validates and redacts approved candidates through
  `Graph.check/2` and persists them with original thread/provider/model
  provenance, `tier: "human-approved"` only when a person approved the proposal
  feeding it (`ctx.approved?`), `"flow"` otherwise. A candidate read before its
  scope was forgotten (the graph's `"forgotten"` marks), or read from memory a
  Start afresh set aside (the graph's `"afresh"`), is refused, and a change
  memory could not write to disk fails the node.
- `memory.search` / `memory.read` (read): search or outline shared memory from
  any flow.

Synchronous taint tracking (`observe/2` + `Host.await_feed/2` gating every MCP
write) remains strictly synchronous in `mc/memory.ex` and is never delegated to
an asynchronous flow.

## Scopes

- **The user's**, read in every thread on the MC.
- **A project's**, keyed by its git remote as the MC reads it (`git:<host>/<owner>/<repo>`,
  lower-cased), so every clone and worktree of a repository shares it whatever
  its path. A project without a remote the MC can read gets `project:<id>`, its
  own. A path on disk is never a key.

## What the plugin observes, and what it cannot

The plugin API gives a plugin turns as events (`turns:observe`): when a turn
starts, with its provider, model and whether it starts a new conversation, and
each item, with the name of the tool it called. That is all the poisoning guard
reads. Nothing of a turn is kept.

- A thread whose conversation called a tool that brings outside content in may
  still read memory, but what it writes waits for the user as a proposal. Outside
  content is a tool by name: web fetch and search under the names providers give
  them (a provider's own search that names no tool by its item's kind), any MCP
  server's tool other than HAL-C2's, and HAL-C2's browser and device tools
  (`preview_*`, `device_*`). The thread writes straight to memory again once
  its agent starts a new conversation that is handed nothing of the earlier ones.
- A new conversation the MC hands the thread's earlier one, whole or cut to fit,
  goes on with what that took in: after a switch to another provider, a lost
  provider session, or a fork its provider cannot make. The start of a turn says
  so (`"handedHistory"`, `HalC2.Plugins.Kinds`). So does one gone back to on a
  provider the thread had left.
- A thread another thread delegated (`delegate_task`, or a provider's own
  subagent, as the thread's lineage records it) starts as tainted as the thread
  that delegated it, and becomes tainted when that thread does, for as long as
  the plugin knows it, whichever conversation it is in. The plugin asks the MC
  for the thread's lineage when its turn starts (`Host.lineage/2`).
- A fork goes on with its source's conversation. It is judged once, at its first
  turn the plugin hears, by what it carries over: the turns it
  copied, which tell a fork taken before the outside content came in from one
  taken after, then what reached its source that no turn shows (from the thread
  that delegated it, through missed events, or from the source it was itself
  forked from). A source that was deleted or moved to another machine by then
  cannot be asked, so its fork's writes wait. What reaches the source later does
  not reach the fork.
- A fork merged back hands its work to the turn that takes it, so from that turn
  the thread's writes wait if the fork ever took in outside content, after the
  merge included: neither the merged work nor the fork's turns say which came
  first. They wait too for a fork the plugin cannot judge: deleted, moved to
  another machine, or running a turn the plugin did not hear start. Merge-backs
  taken while the plugin was off are judged at the thread's next turn.
- Rewinding a thread takes outside content out of its own conversation, a fork
  merged back into a dropped turn included, not out of the threads it had reached.
  The plugin finds that out when it judges the thread again, not as it is rewound.
  So a merged fork and a thread that delegated are
  judged by the turns they dropped too, which the MC keeps
  (`Host.history/3`, `dropped: true`, which names their calls without what those
  were asked or answered). A fork keeps the turns it copied, and waits for a fork
  merged into its source before it was taken, rewound by then or not. A flow
  proposes nothing from a turn that was rewound.
- A tool is judged by its name only. A shell command that downloads a page
  (`curl` in `Bash`) is not seen as outside content, and neither is what a
  file in the repository says.
- A conversation the plugin did not follow from its start (it was off, or was
  restarted) is judged by its ended turns as the MC keeps them, read back 50 at a
  time up to 500. A turn a provider's subagent worked in counts as outside
  content, since the subagent's calls are out of the plugin's sight. If the
  history cannot be read, runs longer, or was imported, the thread's writes wait
  for review.
- When the feed drops turn events, every thread the plugin follows is treated as
  having taken in outside content, and so is each conversation that starts while
  events sent before the drop may still be arriving. A fork taken later from any of
  them waits too, though the source had called an outside tool already: what was
  missed may be from before the call. The same holds when the feed
  process goes away or is replaced: what it would have delivered is unknown.
- Which thread wrote a fact is known for certain: the MCP server binds each
  tool call to its thread. Its title is kept with the fact, redacted like the
  fact. Which provider and model wrote it is what the
  thread's last turn started with.
- Secrets that look like one (provider and cloud tokens, private keys, JWTs,
  credentials in a URL, `password=…`-style assignments) are replaced by
  `[redacted]` before anything is kept, in what agents and the user write alike,
  and the agent is told. A delete naming something that looks like a secret is
  refused, since memory holds none. Anything else secret is up to the agents
  and the user.

## Keeping memory

The graph is kept in `memory.json` in the plugin's data folder, written whole
(to a temporary file, then renamed) after each change. A file that cannot be
read is left alone and memory is held: the tools refuse until the user reads it
again or starts afresh on the page, which keeps the unreadable file beside the
new one as `memory.json.unreadable-<time>` (never over an earlier one). A file
that parses but is not a graph this plugin wrote is held the same way. Proposals
are kept with the graph; forgetting a scope drops the ones waiting for it.
Which threads took in outside content is not kept: after a restart, what a
thread writes waits for review until its next turn starts, and the plugin then
judges its conversation by its history. A delegated thread's writes also wait
until the thread that delegated it, and each one above that, has been judged
this way, also when that thread's next turn starts a new conversation: its own
writes then start afresh, but a taint found in what it ran before reaches the
threads it delegated, those the plugin hears of only later included, since the
plugin cannot tell when they were delegated.
