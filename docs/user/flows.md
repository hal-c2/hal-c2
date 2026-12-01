# Nodes

A flow runs steps when something happens: a timer, a message, or you. You build it from
nodes. Each node takes what its inputs carry, does one thing and passes its outputs on. A
flow lives on the machine you made it on.

## In the terminal

Press `Ctrl+X` and then `o`, or pick **Flows** from the command palette. The list shows
whether each flow is on, off, or held, and why.

Open a flow to see its nodes in the order they run, each with what it did in the last run.
From there you can run it, cancel a run, turn it on or off, add a node, and open a node to
change its label, its settings and what it connects to. **Connect…** lists only the
connections whose two ends carry the same kind of value.

**Picture** draws the whole flow as text. It can't be edited there.

A setting is typed on one line: separate the entries of a list with commas, and write `\n`
where a long text starts a new line.
