# Memory

Memory is an MC plugin (see [Plugins](plugins.md)) that gives every agent on a
machine one memory, whatever its provider. A Codex thread can find what a
Claude thread remembered last week about a service, a convention or a
decision, and you can see who wrote each fact and correct it.

## Start

Put the `memory` folder from this repository's `plugins/` into your MC's
`plugins` folder. With the MC running, select **Look for plugins** beside the
machine's name in **Settings › Plugins**, then turn Memory on there. From the
next turn on, agents have the memory tools (`memory_search`, `memory_open`,
`memory_read`, `memory_create`, `memory_add_observations`, `memory_delete`) in
HAL-C2's MCP server. Agents use them when they see a reason to. To make one
check memory first, say so in your project's `AGENTS.md` or in your message.

## Remember from turns (shipped flow)

Memory also ships a **Remember from turns** flow (`plugin:memory:memory`) on
the **Flows** canvas, turned **off** by default. Turn it on when you want
HAL-C2 to watch finished turns and suggest memories automatically:

1. **When a turn ends** (`trigger.turn`) listens for completed turns (ignoring
   threads started by flows themselves). It is set not to pass on the turn's
   text, so the flow's run history keeps none of it.
2. **Extract memories** (`memory.extract`) reads the turn's answer and looks
   for explicit markers
   (`Remember:`, `Memory:`, `Decision:`, `Convention:`, `Fact:`) or matching
   markdown sections (`## Remember`, `## Decisions`, `## Conventions`,
   `## Facts`), redacts secrets, and skips turns that have no candidates,
   came from a thread that took in outside content, or, with its `project`
   scope, came from a thread in no project. It also skips a turn when the
   thread has started a new conversation since that was not handed the earlier
   one, or was deleted or moved to another machine.
3. **Approve memories** (`proposal`) pauses and shows you the extracted
   summary before anything is stored. What you see is what gets saved: when
   the summary is too long to show, the facts left out are not saved either.
4. **Save to memory** (`memory.save`) persists approved entries with
   `human-approved` trust and the original thread, provider and model
   provenance, enforcing secret redaction again. A flow that saves without
   you approving (a proposal set to apply without asking, say) marks what it
   saves as saved by a flow instead. If memory cannot be written to disk, the
   run fails saying so.

**Forget all** on the Memory page also covers proposals this flow is still
waiting on: approving one afterwards saves nothing to the forgotten scope.
**Start afresh** does the same for every proposal waiting from before it, as
the new memory cannot know what the unreadable one forgot.

Because it is an ordinary flow, you can edit it on the canvas (for example,
switch its scope to `user`, insert an LLM summarization step, or build other
flows with `memory.extract`, `memory.save`, `memory.search` and `memory.read`)
and revert it to what the plugin ships whenever you like. Leaving it off keeps
Memory working purely through the agent MCP tools and the Memory page.

## Whose memory

- **Yours** is read in every project. Agents write there what holds for you
  wherever you work, such as how you like pull requests.
- **A repository's** is shared by every clone and worktree of it on the
  machine, however the remote is spelled. A project without a remote has
  memory of its own.

Memory stays on the machine that runs the plugin. Other machines in your
cluster keep their own.

## Outside content waits for you

Once a conversation has fetched a web page, searched the web, used the
browser or called another MCP server, its agent can still read memory, but
what it wants to remember or delete waits for you. The **Memory** page lists
these changes under **Waiting for you**, with the thread that proposed them and
why they wait: **Approve** applies one, **Reject** drops it. When the agent
starts a new conversation in that thread, it writes to memory directly again.
Switching the thread to another provider is not a new start: the new agent is
handed the conversation so far, so its changes keep waiting.

A thread an agent delegated work to inherits this: once the thread that
delegated it has taken in outside content, its changes wait for you too, even
after either agent starts a new conversation.

A fork carries on the conversation it was forked from, so its changes wait too
when that conversation had taken in outside content by the point you forked it
at. They also wait when the original thread was deleted or moved to another
machine before the fork's first turn.

Merging a fork back works the same way: once a thread takes the work of a fork
that had taken in outside content, its changes wait. They also wait when the
fork was deleted, moved to another machine or still running by then. Rewinding the
fork afterwards does not change this: the thread already has its work.

Changes also wait when the plugin could not follow the conversation: one that
was already running when you turned the plugin on or restarted it (and a
thread it delegated, until that conversation runs another turn or starts a new
one), one with
more turns behind it than the plugin reads back, one that goes on from an
imported history, or any conversation running while the plugin missed turn events
because the MC was busy.

The plugin judges a conversation by the names of the tools its agent called. It
does not see a page downloaded with a shell command, or what a file in the
repository says.

## Secrets

Tokens, keys, passwords and credentials in URLs are replaced by `[redacted]`
before anything is kept, in facts and in the thread titles kept with them, and
the agent is told. Only secrets that look like one are caught, so keep
credentials out of memory all the same.

## Change and remove memory

On the **Memory** page, open a scope to see its entities and facts, each with
the thread and provider that wrote it, how far it is trusted and when. You can
**Edit** or **Delete** a fact, delete an entity or a relation, add a fact of
your own, or **Forget all** to clear a scope, which also drops the changes
waiting for it, here and in flows. A fact you edit, add or approve is marked as
approved by you.
With more than one machine running the plugin, pick the machine at the top.

If the plugin cannot read its memory file, memory is held: agents can neither
read nor change it. **Read it again** tries once more; **Start afresh** begins an
empty memory and keeps the unreadable file beside it.
