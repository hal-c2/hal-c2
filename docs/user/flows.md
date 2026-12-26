# Nodes

A flow runs steps when something happens: a timer, a message, or you. You build it from
nodes. Each node takes what its inputs carry, does one thing and passes its outputs on. A
flow lives on the machine you made it on.

Every edit goes to your MC as you make it, so another device with the same flow open sees it at
once. A flow can be turned off without deleting it, and when the MC holds a flow (it needs
something it lacks) its page says why.

## On the desktop

Open **Flows** from the sidebar, run **Open flows** from the command palette, or press
`Ctrl+Alt+N` (`Cmd+Alt+N` on a Mac). The page lists every flow on the environment; pick one to
open it in the editor, or make a new one.

When your MCs form a cluster, the page lists the flows of every machine in it, each under the
name of the machine it lives on, and whatever you do to a flow happens on that machine. A new
flow is made on this machine unless you pick another when you name it. While a machine is
offline its flows stay listed but greyed out, and come back when it does. The phone's Flows
screen works the same way; the terminal client still shows only the flows of the MC it is
paired with.

### Editing

- **Add a node** with `Shift+A`, the **+** button above the canvas, or a right-click on an empty part of the
  canvas; it lands where you opened the menu. Type to search the node types by name.
- **Wire** an output socket to an input by dragging between them. While you drag, only inputs
  that take that kind of value light up; the MC refuses a wire that would make a loop, and the
  editor says why. An input can take several wires, for example a schedule and a manual
  trigger both starting one step. When more than one of them delivers a value in a run, the
  input keeps the one the run reached first (top to bottom, then left to right).
- **Select** by clicking a node, or by dragging a box on the canvas; `Ctrl+A` selects everything.
  `Delete`, `Backspace` or `X` removes the selection with its wires, and `H` collapses or expands
  it.
- **Zoom** with the wheel (or `+` and `-`) in fixed steps; `Home` or the frame button fits the whole flow in view.
  Drag the canvas with the middle button (or `Alt` and the left), or scroll with a touchpad, to pan.
- **Undo and redo** with `Ctrl+Z` and `Ctrl+Shift+Z`. They step back through your own edits in
  this window only; another device's edits are not undone.

The panel on the right shows the selected node's settings. Changes there are sent as you make
them.

The **GitHub** trigger watches a repository (`owner/name`, or `host/owner/name` on GitHub
Enterprise; capitalization does not matter) and starts the flow when an issue or pull request there
opens, gains a label, or gets a new comment; its settings can narrow that to some of those events,
one label, and how often to look. For an opening or a comment, a label setting matches the labels
the item has when the trigger looks at it, so an item labelled just after it opened can match its
opening; for a label added, it matches the label that was added, even one gone again by the time the
trigger looks. A trigger that hears both openings and labels starts one run for an issue or pull
request opening and one more for each label it was opened with, as GitHub reports those labels as
added: there is no merging of a labelled opening into one run. It runs through this machine's `gh` sign-in, and every flow watching the same
repository shares one look, as often as the shortest interval any of them asks for, so a trigger
with a longer interval can hear sooner than it asks. Turning a flow on starts watching from the start
of the second it is turned on, not from what the repository already holds; turning it off and back
on does the same. A flow that cannot start stays on, says why, and tries again at each look. When
GitHub cannot be reached, or the GitHub plugin is off, the flow says why, in the list and in the
open flow, until a look succeeds again or the flow is turned off.

**For each** runs one node type over every item of a list, up to its **At most at once** (1 to 16) at a time, and passes on the results in the list's order; the first item that fails fails
the node, and cancelling the run stops every agent its items have going. It cannot run a lock: put
the lock before it. **Lock** holds a key, such as `issue-{{number}}`, from where the run reaches it until
the run ends, so a second run reaching a lock with the same key, in this flow or another on the
same machine, waits there until the first is done. Two runs that take keys in opposite orders
could wait on each other forever; instead, the run whose wait would close that loop fails at its
lock, naming the keys, and the other goes on. Take keys in the same order everywhere to avoid it.
After a restart, the run takes its locks' keys again as it goes on; if one of them can no longer be
taken, that lock fails and nothing after it runs.
**Filter** keeps the items (or the value)
whose field equals what you give it; when it keeps nothing, the nodes after it are skipped.

An **Agent** node with **Report fields** asks the agent to end its answer with a report, one JSON
object with those fields, and passes it on as **Report**. When the report lacks a field, the
node tells the agent what is missing in the same thread and waits for a report that has it,
three times at most before it fails. **Comment on GitHub** comments on the issue or pull request
it is given, through this machine's `gh` sign-in, with the text fed into it or its own
**Comment**, where `{{title}}`, `{{number}}` and the item's other fields are filled in.

### Runs

**Run now** starts the flow by hand, and **Cancel run** stops a run in progress. While a flow is
open, each node shows how it did in the latest run, with the error on a node that failed, and
each wire a short preview of the value it carried. A node is skipped, and drawn dimmed, when one
of its required inputs had nothing that completed, so the nodes after it are skipped too. A
trigger that did not start the run is skipped as well. Select a node and choose **Full value** on an
output to fetch the whole of what it produced.

A **Proposal** node stops the run until someone approves or rejects what it proposes. The
proposal shows under the flow's name, on the desktop and on a phone, with **Approve** and
**Reject**. The run waits for as long as it takes, even across a restart, and only the first answer counts.

A run keeps what each node produced, trigger values included: a turn's answer, a page's text, a
comment or webhook body. To keep those out of storage, turn off **Keep trigger values** in the
flow's menu (in the terminal, on the open flow). The run still passes them on, but its record
shows them as **Not kept**. A run taken up again after a restart reads a turn's answer from the
thread once more, if it is still the answer the flow started with; a value it cannot read again
unchanged fails the node that needs it, saying the flow does not keep its trigger's values.

What a node makes from those values is left out too, such as the text of a **Template** that adds
a prefix to a turn's answer, or an error that quotes it. After a restart, a template's text is
worked out again. An agent's answer or a posted comment's address is not, since the flow never does
such a step twice, so a node that still needed it fails. A proposal shows its text while it waits,
since that is what gets approved, and drops it once decided. What a flow remembers between runs
with **Write state** is kept, since that is what the node is for. The Memory plugin's flow ships
with keeping off.

## In the terminal

Press `Ctrl+X` and then `o`, or pick **Flows** from the command palette. The list shows
whether each flow is on, off, or held, and why.

Open a flow to see its nodes in the order they run, each with what it did in the last run.
From there you can run it, cancel a run, turn it on or off, add a node, and open a node to
change its label, its settings and what it connects to. **Connect…** lists only the
connections whose two ends carry the same kind of value. A port that takes or gives
anything connects to every kind. An input can take several
connections, so a step can be fed by whichever of two triggers started the run.

A node shows as skipped, not failed, when the run never reached it: a trigger that did
not start the run, or a node whose required input got nothing, and what depends on it.

A run waiting on a proposal shows it at the top of the flow, with **Approve** and **Reject**.

**Picture** draws the whole flow as text. It can't be edited there.

A setting is typed on one line: separate the entries of a list with commas, and write `\n`
where a long text starts a new line. When an entry itself holds a comma, write the list as
JSON: `["bugs, urgent", "support"]`.
