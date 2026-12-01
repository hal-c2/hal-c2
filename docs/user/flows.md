# Flows

A flow is a small automation drawn as a graph: a trigger starts it, each node hands what it made
to the next along a wire, and the last nodes do something with the result. Open **Flows** from
the sidebar, run **Open flows** from the command palette, or press `Ctrl+Alt+N` (`Cmd+Alt+N` on a
Mac). The page lists every flow on the environment; pick one to open it in the editor, or make a
new one.

Every edit goes to your MC as you make it, so another device with the same flow open sees it at
once. A flow can be turned off without deleting it, and when the MC holds a flow (it needs
something it lacks) the page says why.

## Editing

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

## Runs

**Run now** starts the flow by hand, and **Cancel run** stops a run in progress. While a flow is
open, each node shows how it did in the latest run, with the error on a node that failed, and
each wire a short preview of the value it carried. A node is skipped, and drawn dimmed, when one
of its required inputs had nothing that completed, so the nodes after it are skipped too. A
trigger that did not start the run is skipped as well. Select a node and choose **Full value** on an
output to fetch the whole of what it produced.
