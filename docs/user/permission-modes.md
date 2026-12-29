# Permission modes

Permission modes control when an agent needs your approval to act. Choose a mode in the message
composer; it applies to that thread at once. Muse Code also applies it to a turn already running,
including approvals it is waiting on; other providers use it from the next turn, so answer any
approvals still showing.

Set the default for new threads in **Settings › General › New threads › Permissions**.
Projects can override the environment default. New threads use this setting rather than the
mode of the thread you were viewing. The initial default is **Full access**; existing threads
and modes you choose in a draft keep their permissions. An administrator can limit the modes a
machine allows ([Managed policy](./managed-policy.md#the-most-permission-a-thread-may-have)).

| Mode                  | Behavior                                                                              |
| --------------------- | ------------------------------------------------------------------------------------- |
| **Supervised**        | Requests approval for commands and file changes.                                      |
| **Auto-accept edits** | Approves file edits automatically; other actions can still require approval.          |
| **Auto**              | Uses the provider's automatic review to approve routine actions and ask about others. |
| **Full access**       | Allows commands and edits without approval prompts.                                   |

Approve or reject requests in the conversation to let the agent continue. Permission modes do
not prevent the agent from asking questions about the task.

## Provider differences

Providers enforce permissions differently. Some read-only actions can proceed in **Supervised**.
**Auto** uses automatic review on Codex, Claude, and Cursor; providers without an equivalent,
including OpenCode and Antigravity, fall back to asking.

For Grok, **Always allow this session** remembers the matching command or tool input. Other
actions still require approval.

For Codex, **Always allow this session** covers every later command, or every later file change if
that is what you allowed. Allowing commands also covers a command Codex wants to run outside its
sandbox. Requests for network access, extra permissions or input to a command that is already
running still ask, and extra permissions you approve last only until the turn ends. The allowance
ends when the Codex session ends, when HAL-C2 restarts, and as soon as you change the permission
mode, even if you change it back. An agent that approves its own subagent's request approves only
that one.

Claude's own safety checks still ask in **Full access**, for example about a delete whose path could
turn out empty. When such a check names a safer way to write the delete, HAL-C2 has Claude write it
that way instead of asking you. If Claude sends the same command again, you are asked.

Antigravity can still send native approval requests in **Full access**. It only offers remembered
approvals for actions that support them.

Muse Code offers only **Supervised** and **Full access**.

See the [provider guides](./install.md#providers) for setup and provider-specific limits.
