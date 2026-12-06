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
one label, and how often to look. A label setting matches the labels an item has when the trigger
looks at it, so an item labelled just after it opened can match its opening. When the trigger hears
openings, an issue or pull request opened with labels starts one run, not one more for each label.
GitHub cannot tell a label set when the item was opened from one added just after, so when the
trigger started a run for the opening and has not been turned off and on or changed since, any label
added within four seconds of the opening joins that run instead of starting its own, even one the
run did not see. A trigger that did not start one (it listens only for labels, was turned on or
changed after the opening, or its label setting did not match the opening) starts a run for the
label. A label added later starts its own run, and so, rarely, can a label set at the opening that
GitHub reports more than four seconds late. GitHub lists more than 100 rows changed in the same
second a page at a time, and a row deleted meanwhile can push one past unread; the trigger reads
such a second again until it finds nothing new there, but a deletion that pushes the same row past
on two reads in a row hides it. It runs through this machine's `gh`
sign-in, and every flow watching the same repository shares one look. Turning a flow on starts
watching from now, not from what the repository already holds; turning it off and back on does the
same. A flow that cannot start stays on, says why, and tries again at each look. When GitHub cannot
be reached, or the GitHub plugin is off, the flow says why, in the list and in the open flow, until
a look succeeds again or the flow is turned off.

### Runs

**Run now** starts the flow by hand, and **Cancel run** stops a run in progress. While a flow is
open, each node shows how it did in the latest run, with the error on a node that failed, and
each wire a short preview of the value it carried. A node is skipped, and drawn dimmed, when one
of its required inputs had nothing that completed, so the nodes after it are skipped too. A
trigger that did not start the run is skipped as well. Select a node and choose **Full value** on an
output to fetch the whole of what it produced.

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

**Picture** draws the whole flow as text. It can't be edited there.

A setting is typed on one line: separate the entries of a list with commas, and write `\n`
where a long text starts a new line. When an entry itself holds a comma, write the list as
JSON: `["bugs, urgent", "support"]`.
