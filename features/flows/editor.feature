# Sources:
#   vision.md and spec.md of the flows campaign (2026-12-01): "everything is nodes"
#   packages/contracts/src/flow.ts (flow, flowNode, flowEdge, flowRun, FlowNodeTypeSpec)
#   packages/contracts/src/rpc.ts (flow.nodeTypes, flow.create, flow.rename, flow.delete, flow.setEnabled,
#     flow.setKeepTriggerValues,
#     flow.node.add, flow.node.update, flow.node.move, flow.node.remove, flow.edge.connect,
#     flow.edge.disconnect, flow.runNow, flow.run.cancel, flow.run.decide, flow.run.value)
#   packages/contracts/src/keybindings.ts (flows.open)
#   command palette: "Open flows" (flows.open)
#   packages/qml/HalC2/Bricks/FlowsPage.qml, NodeEditor.qml, NodeAddMenu.qml, NodeInspector.qml, js/nodeGraph.js
#   apps/desktop/shell/src/controllers/flows/mod.rs
#   Run by apps/desktop/shell/tests/features (steps/flows.rs).
#   Blender's node editor, as the interaction reference only

Feature: Editing flows as nodes
  A flow is a graph of nodes joined by typed wires: a trigger starts it, each step hands its
  output on, and an effect does something with the result. The Flows page lists every flow on
  the environment and opens one in a canvas editor. Every edit is sent to the MC as it is made
  and shown once the MC has taken it, so two people editing one flow see the same graph. What the
  MC itself decides (refusing a wire, running a flow) is in flows.feature. The phone's outline is
  in mobile.feature and the terminal's in tui.feature.

  Background:
    Given a connected environment

  Rule: The Flows page lists the environment's flows

    @desktop @mobile
    Scenario: The user opens the Flows page from the command palette
      When the user runs "Open flows" from the command palette
      Then the Flows page is shown

    @desktop @mobile
    Scenario: The user opens the Flows page with its keybinding
      When the user presses the "flows.open" keybinding
      Then the Flows page is shown

    @desktop @mobile
    Scenario: The Flows page lists the flows by name
      Given the environment has flows "Triage" and "Daily digest"
      When the user opens the Flows page
      Then the Flows page lists "Daily digest, Triage"

    @desktop @mobile
    Scenario: A Flows page still waiting for its list says so
      Given the environment has flows "Triage"
      When the user opens the Flows page before the environment has listed its flows
      Then the Flows page says it is loading the flows
      When the environment lists its flows
      Then the Flows page lists "Triage"

    @desktop @mobile
    Scenario: The user creates a flow and it opens
      When the user opens the Flows page
      And the user creates a flow named "Release notes"
      Then the Flows page lists "Release notes"
      And the flow "Release notes" is open in the editor

    @desktop @mobile
    Scenario: The user renames a flow
      Given the environment has flows "Triage"
      When the user opens the Flows page
      And the user renames the flow "Triage" to "Issue triage"
      Then the Flows page lists "Issue triage"

    @desktop @mobile
    Scenario: The user deletes a flow
      Given the environment has flows "Triage" and "Daily digest"
      When the user opens the Flows page
      And the user deletes the flow "Triage"
      Then the Flows page lists "Daily digest"

    @desktop @mobile
    Scenario Outline: The user turns a flow <state>
      Given the environment has flows "Triage"
      When the user opens the Flows page
      And the user turns the flow "Triage" <state>
      Then the flow "Triage" is shown <state>

      Examples:
        | state |
        | off   |
        | on    |

    @desktop @mobile
    Scenario: The user stops a flow keeping its trigger's values
      Given the environment has flows "Triage"
      When the user opens the Flows page
      And the user stops the flow "Triage" keeping its trigger's values
      Then the MC is asked to stop "Triage" keeping its trigger's values

    @desktop @mobile
    Scenario: A flow the MC holds says why
      Given the environment has a flow "Planner" held because "The planner plugin is turned off."
      When the user opens the Flows page
      Then the flow "Planner" says "The planner plugin is turned off."

    # The list row and the open flow show `triggerError` in the warning colour
    # (packages/qml/HalC2/Bricks/FlowsPage.qml, packages/qml/HalC2/Mobile/FlowsScreen.qml).
    # flows.feature's "GitHub being unreachable shows on the flow" proves the MC's half.
    @desktop @mobile
    Scenario: A flow whose trigger cannot reach its source says why until it can
      Given the environment has a flow "Triage" whose trigger says "GitHub cannot be reached: timeout"
      When the user opens the Flows page
      Then the flow "Triage" says "GitHub cannot be reached: timeout"
      When the trigger of "Triage" reaches its source again
      Then the flow "Triage" no longer says "GitHub cannot be reached: timeout"

  Rule: The editor shows the open flow's graph

    @desktop @mobile
    Scenario: Opening a flow shows its nodes and wires
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      When the user opens the flow "Triage"
      Then the editor shows the nodes "Manual trigger, Template"
      And the editor shows 1 wire

    @desktop @mobile
    Scenario: Another client's edit shows without a reload
      Given the user has the flow "Triage" open
      When another client adds a "Post to Slack" node to "Triage"
      Then the editor shows the node "Post to Slack"

    @desktop @mobile
    Scenario: Closing a flow stops following it
      Given the user has the flow "Triage" open
      When the user closes the flow
      Then the client no longer follows the flow "Triage"

  Rule: The user edits the graph

    @desktop @mobile
    Scenario: The user adds a node from the add menu
      Given the user has the flow "Triage" open
      When the user adds a "Template" node from the add menu
      Then the MC is asked to add a "text.template" node to "Triage"
      And the editor shows the node "Template"

    @desktop @mobile
    Scenario: A node added on the canvas lands where the add menu was opened
      Given the user has the flow "Triage" open
      When the user opens the add menu on the canvas and adds a "Template" node
      Then the MC is asked to add the node under where the add menu was opened

    @desktop @mobile
    Scenario: The add menu finds a node type by name
      Given the user has the flow "Triage" open
      When the user searches the add menu for "slack"
      Then the add menu offers "Slack message, Post to Slack"

    @desktop @mobile
    Scenario: The user wires an output to an input of the same type
      Given the flow "Triage" has a "Manual trigger" node and a "Template" node
      And the user has the flow "Triage" open
      When the user wires "Manual trigger" to "Template"
      Then the MC is asked to connect "Manual trigger" to "Template"
      And the editor shows 1 wire

    @desktop @mobile
    Scenario: The user wires a second feeder into an input that is already wired
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the flow "Triage" has a "Schedule" node
      And the user has the flow "Triage" open
      When the user wires "Schedule" to "Template"
      Then the MC is asked to connect "Schedule" to "Template"
      And the editor shows 2 wires

    @desktop @mobile
    Scenario: Wiring the same two sockets again keeps the one wire
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the user has the flow "Triage" open
      When the user wires "Manual trigger" to "Template"
      Then the MC is not asked to connect anything
      And the editor shows 1 wire

    @desktop @mobile
    Scenario: A wire the MC refuses is not drawn and the reason is said
      Given the flow "Triage" has a "Template" node and a "Post to Slack" node
      And the MC refuses wires in "Triage" because "That would make a loop."
      And the user has the flow "Triage" open
      When the user wires "Template" to "Post to Slack"
      Then the editor shows 0 wires
      And the user is told "That would make a loop."

    @desktop @mobile
    Scenario: A dragged wire only offers sockets of a matching type
      Given the user has a flow open with a text output and a number input
      When the user drags a wire from the text output
      Then the number input is marked as not taking it

    @desktop @mobile
    Scenario: The user removes a wire
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the user has the flow "Triage" open
      When the user removes the wire from "Manual trigger" to "Template"
      Then the editor shows 0 wires

    @desktop @mobile
    Scenario: Moving a node is sent once, when it is dropped
      Given the flow "Triage" has a "Template" node
      And the user has the flow "Triage" open
      When the user drags the "Template" node somewhere else
      Then the MC is asked to move it once
      And the "Template" node stays where it was dropped

    @desktop @mobile
    Scenario: Deleting the selected nodes takes their wires with them
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the user has the flow "Triage" open
      When the user selects "Template" and deletes the selection
      Then the editor shows the nodes "Manual trigger"
      And the editor shows 0 wires

    @desktop @mobile
    Scenario: The user selects nodes with a box
      Given the user has a flow open with three nodes in a row
      When the user drags a box around the first two
      Then the first two nodes are selected

    @desktop @mobile
    Scenario: Collapsing a node keeps its wires
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the user has the flow "Triage" open
      When the user collapses the "Template" node
      Then the "Template" node shows only its title
      And the editor shows 1 wire

    @desktop @mobile
    Scenario: The user expands a collapsed node again
      Given the flow "Triage" has a collapsed "Template" node
      And the user has the flow "Triage" open
      When the user expands the "Template" node
      Then the "Template" node shows its sockets

    @desktop @mobile
    Scenario: The user changes a node's setting in the inspector
      Given the flow "Triage" has a "Template" node
      And the user has the flow "Triage" open
      When the user selects the "Template" node
      And the user sets its "template" to "Hello {{name}}"
      Then the MC is asked to set the "Template" node's "template" to "Hello {{name}}"

    # A setting's control follows its type, and the MC is sent the typed value, not its text.
    @desktop @mobile
    Scenario: A number setting is sent as a number
      Given the flow "Triage" has a "Filter" node
      And the user has the flow "Triage" open
      When the user selects the "Filter" node
      And the user sets its "limit" to "25"
      Then the MC is asked to set the "Filter" node's "limit" to the number 25

    @desktop @mobile
    Scenario: An on/off setting is a switch
      Given the flow "Triage" has a "Filter" node
      And the user has the flow "Triage" open
      When the user selects the "Filter" node
      And the user turns on its "ignoreCase"
      Then the MC is asked to set the "Filter" node's "ignoreCase" to on

    @desktop @mobile
    Scenario: A choice setting offers the node type's options
      Given the flow "Triage" has a "Filter" node
      And the user has the flow "Triage" open
      When the user selects the "Filter" node
      And the user chooses "Starts with" for its "match"
      Then the MC is asked to set the "Filter" node's "match" to "prefix"

    @desktop @mobile
    Scenario: A list setting takes one entry per line, so an entry may hold a comma
      Given the flow "Triage" has a "Filter" node
      And the user has the flow "Triage" open
      When the user selects the "Filter" node
      And the user writes the lines "#ops, alerts" and "#dev" in its "channels"
      Then the MC is asked to set the "Filter" node's "channels" to the entries "#ops, alerts" and "#dev"

    @desktop @mobile
    Scenario: The user undoes and redoes an edit
      Given the flow "Triage" has a "Template" node
      And the user has the flow "Triage" open
      When the user drags the "Template" node somewhere else
      And the user undoes
      Then the MC is asked to move the "Template" node back
      When the user redoes
      Then the MC is asked to move the "Template" node where it was dropped

    @desktop @mobile
    Scenario: Undoing a deletion brings the node and its wires back
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the user has the flow "Triage" open
      When the user selects "Template" and deletes the selection
      And the user undoes
      Then the editor shows the nodes "Manual trigger, Template"
      And the editor shows 1 wire

    @desktop @mobile
    Scenario: Zoom moves in steps and frames the whole graph on request
      Given the user has a flow open with three nodes in a row
      When the user zooms in once
      Then the editor is at the next zoom step
      When the user frames the whole graph
      Then every node is in view

  Rule: The editor shows how a run went

    @desktop @mobile
    Scenario: The user runs a flow now
      Given the user has the flow "Triage" open
      When the user runs the flow now
      Then the MC is asked to run "Triage"

    @desktop @mobile
    Scenario: Each node shows its status in the latest run
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the latest run of "Triage" completed "Manual trigger" and failed "Template" with "Missing name"
      When the user opens the flow "Triage"
      Then the "Manual trigger" node is shown completed
      And the "Template" node is shown failed with "Missing name"

    @desktop @mobile
    Scenario: A node the run skipped is shown skipped, not failed
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the latest run of "Triage" failed "Manual trigger" with "No token" and skipped "Template"
      When the user opens the flow "Triage"
      Then the "Manual trigger" node is shown failed with "No token"
      And the "Template" node is shown skipped

    @desktop @mobile
    Scenario: The user cancels a running flow
      Given the flow "Triage" has a run in progress
      And the user has the flow "Triage" open
      When the user cancels the run
      Then the MC is asked to cancel that run

    @desktop @mobile
    Scenario: The user approves a proposal a run waits on
      Given the flow "Triage" has a run waiting on the proposal "Close issue 12"
      And the user has the flow "Triage" open
      Then the proposal "Close issue 12" is shown
      When the user approves the proposal
      Then the MC is asked to approve that proposal
      And no proposal is shown

    @desktop @mobile
    Scenario: The user rejects a proposal a run waits on
      Given the flow "Triage" has a run waiting on the proposal "Close issue 12"
      And the user has the flow "Triage" open
      Then the proposal "Close issue 12" is shown
      When the user rejects the proposal
      Then the MC is asked to reject that proposal
      And no proposal is shown

    @desktop @mobile
    Scenario: The full value a node produced is fetched only when asked
      Given the latest run of "Triage" gave the "Template" node the preview "Hello Ada"
      And the user has the flow "Triage" open
      When the user selects the "Template" node
      Then the inspector shows "Hello Ada"
      And the MC has not been asked for the full value
      When the user asks for the full value of the "Template" node's "text" output
      Then the MC is asked for that value once

    @desktop @mobile
    Scenario: A value the run did not keep is shown as not kept
      Given the latest run of "Triage" did not keep the "Template" node's "text" output
      And the user has the flow "Triage" open
      When the user selects the "Template" node
      Then the inspector shows the "text" output as not kept
