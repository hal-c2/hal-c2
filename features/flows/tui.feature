# Sources:
#   apps/tui/src/host/sections/flows.ts
#   packages/contracts/src/rpc.ts (flow.run.cancel, flow.run.decide,
#     flow.setKeepTriggerValues)
#   packages/client-runtime/src/state/flows.ts
#   docs/user/flows.md

@tui
Feature: Flows in the terminal
  The terminal has no canvas: it lists the flows, shows one flow's nodes in the
  order they run, changes them with pick lists, and draws the graph as text.

  Background:
    Given the terminal client is connected to an MC with flows

  Rule: The flows list

    Scenario: The leader key opens the flows
      Given the MC has a flow "Triage" that is on
      When the user presses "Ctrl+X" and then "o"
      Then the flows list shows "Triage" as "On"

    Scenario: The command palette opens the flows
      Given the MC has a flow "Triage" that is on
      When the user opens the flows from the command palette
      Then the flows list shows "Triage" as "On"

    Scenario: The list says whether each flow is on, off or held, and why
      Given the MC has a flow "Triage" that is on
      And the MC has a flow "Digest" that is off
      And the MC holds the flow "Spend watch" because "The aws-budget plugin is off."
      When the user opens the flows from the command palette
      Then the flows list shows "Triage" as "On"
      And the flows list shows "Digest" as "Off"
      And the flows list shows "Spend watch" as "Held: The aws-budget plugin is off."

    Scenario: A flow whose trigger cannot reach its source says why until it can
      Given the MC has a flow "Triage" whose trigger says "GitHub cannot be reached: timeout"
      When the user opens the flows from the command palette
      Then the flows list shows "Triage" as "GitHub cannot be reached: timeout"
      When the trigger of "Triage" reaches its source again
      Then the flows list shows "Triage" as "On"

    Scenario: Creating a flow opens its empty outline
      When the user opens the flows from the command palette
      And the user creates a flow named "Release notes"
      Then the MC is asked to create the flow "Release notes"
      And the outline of "Release notes" says it has no nodes yet

    Scenario: A flow created after the user moved on does not take over
      Given the MC has a flow "Triage" that is on
      And the MC is slow to create flows
      When the user opens the flows from the command palette
      And the user creates a flow named "Release notes"
      And the user opens "Triage" from the flows list
      And the MC finishes creating the flow
      Then the MC has the flow "Release notes"
      And the outline is titled "Triage"

    Scenario: A refusal that lands after the user left the flows stays quiet
      Given the MC has a flow "Triage" that is on
      And the MC is slow to rename flows and then refuses because "The flow is busy."
      When the user opens the flow "Triage"
      And the user renames the flow to "Triage issues"
      And the user closes the flows
      And the MC finishes renaming the flow
      Then the status does not mention "Could not rename the flow"

    Scenario: Renaming a flow
      Given the MC has a flow "Triage" that is on
      When the user opens the flow "Triage"
      And the user renames the flow to "Triage issues"
      Then the MC is asked to rename the flow to "Triage issues"
      And the outline is titled "Triage issues"

    Scenario: Deleting a flow asks first
      Given the MC has a flow "Triage" that is on
      When the user opens the flow "Triage"
      And the user asks to delete the flow and declines
      Then the MC is not asked to delete the flow
      When the user asks to delete the flow and accepts
      Then the MC is asked to delete the flow
      And the flows list no longer shows "Triage"

    Scenario: A flow deleted elsewhere closes its outline
      Given the MC has a flow "Triage" that is on
      When the user opens the flow "Triage"
      And the flow "Triage" is deleted on another client
      Then the status says "The flow was deleted."
      And the flows list no longer shows "Triage"

    Scenario: A delete question for a flow deleted elsewhere is withdrawn
      Given the MC has a flow "Triage" that is on
      When the user opens the flow "Triage"
      And the user asks to delete the flow
      And the flow "Triage" is deleted on another client
      Then the page no longer asks a question
      And the flows list no longer shows "Triage"

    Scenario: Turning a flow off
      Given the MC has a flow "Triage" that is on
      When the user opens the flow "Triage"
      And the user turns the flow off
      Then the outline shows the flow as "Off"

    Scenario: Turning a flow back on
      Given the MC has a flow "Digest" that is off
      When the user opens the flow "Digest"
      And the user turns the flow on
      Then the outline shows the flow as "On"

    Scenario: A flow stops keeping its trigger's values
      Given the MC has a flow "Triage" that is on
      When the user opens the flow "Triage"
      Then the outline shows keeping trigger values as "On"
      When the user changes whether the flow keeps its trigger values
      Then the outline shows keeping trigger values as "Off"

    Scenario: Running a flow now
      Given the MC has a flow "Triage" that is on
      When the user opens the flow "Triage"
      And the user runs the flow now
      Then the MC is asked to run the flow
      And the status says "Run requested."

    Scenario: A run that is going can be cancelled
      Given the MC has a flow "Triage" that is on
      And a run of "Triage" is going
      When the user opens the flow "Triage"
      Then the outline offers to cancel the "running" run

    Scenario: A run that waits behind another reads as queued
      Given the MC has a flow "Triage" that is on
      And a run of "Triage" is going
      When the user opens the flow "Triage"
      And the user runs the flow now
      Then the status says "Run requested."
      And the outline offers to cancel the "queued" run

    Scenario: Cancelling a run
      Given the MC has a flow "Triage" that is on
      And a run of "Triage" is going
      When the user opens the flow "Triage"
      And the user cancels the run
      Then the MC is asked to cancel the run
      And the outline no longer offers to cancel a run
      And the outline shows the last run as "cancelled"

    Scenario: A run that ends before the cancel arrives shows how it ended
      Given the MC has a flow "Triage" that is on
      And a run of "Triage" is going
      And the run will complete before the MC cancels it
      When the user opens the flow "Triage"
      And the user cancels the run
      Then the status says "Cancel requested."
      And the outline shows the last run as "completed"

    Scenario: Approving a proposal a run waits on
      Given the MC has a flow "Triage" that is on
      And a run of "Triage" waits on the proposal "Close issue 12"
      When the user opens the flow "Triage"
      Then the outline shows the proposal "Close issue 12"
      When the user approves the proposal
      Then the MC is asked to approve the proposal
      And the status says "Approved."
      And the outline no longer offers to decide a proposal

    Scenario: Rejecting a proposal a run waits on
      Given the MC has a flow "Triage" that is on
      And a run of "Triage" waits on the proposal "Close issue 12"
      When the user opens the flow "Triage"
      And the user rejects the proposal
      Then the MC is asked to reject the proposal
      And the status says "Rejected."
      And the outline no longer offers to decide a proposal

    Scenario: A proposal decided elsewhere first says so
      Given the MC has a flow "Triage" that is on
      And a run of "Triage" waits on the proposal "Close issue 12"
      And another client has already approved the proposal when the user decides
      When the user opens the flow "Triage"
      And the user rejects the proposal
      Then the status says "Could not decide the proposal: That proposal was decided already."
      And the outline no longer offers to decide a proposal

    Scenario: A run the MC refuses says why
      Given the MC holds the flow "Spend watch" because "The aws-budget plugin is off."
      When the user opens the flow "Spend watch"
      And the user runs the flow now
      Then the status says "Could not run the flow: The aws-budget plugin is off."

  Rule: The outline

    Background:
      Given the MC has a flow "Triage" that is on
      And "Triage" runs "Slack message", then "Filter" labelled "Only bugs", then "Create issue"

    Scenario: Nodes are listed in the order they run with their type
      When the user opens the flow "Triage"
      Then the outline lists "1. Slack message", "2. Only bugs", "3. Create issue" in that order
      And the outline shows "2. Only bugs" as "Filter"

    Scenario: Each node shows how the last run left it
      Given the last run of "Triage" completed "Slack message" and failed "Only bugs" with "No text field."
      When the user opens the flow "Triage"
      Then the outline shows "1. Slack message" as "completed"
      And the outline shows "2. Only bugs" as "Filter · failed"
      And the outline shows the last run as "failed"
      When the user opens the node "Only bugs"
      Then the node's page says "No text field."

    Scenario: A value the run did not keep says so
      Given the last run of "Triage" completed "Slack message" without keeping its "text"
      When the user opens the flow "Triage"
      And the user opens the node "Slack message"
      Then the node's page says "Not kept: text"

    Scenario: A node the run skipped does not read as one that failed
      Given the last run of "Triage" failed "Only bugs" and skipped "Create issue"
      When the user opens the flow "Triage"
      Then the outline shows "2. Only bugs" as "Filter · failed"
      And the outline shows "3. Create issue" as "skipped"

    Scenario: A run's progress shows as it happens
      When the user opens the flow "Triage"
      And a run of "Triage" starts at "Slack message"
      Then the outline shows "1. Slack message" as "running"
      When the run moves on to "Only bugs"
      Then the outline shows "1. Slack message" as "completed"
      And the outline shows "2. Only bugs" as "Filter · running"

    Scenario: Going back from a node to the outline, the list and the conversation
      When the user opens the flow "Triage"
      And the user opens the node "Only bugs"
      And the user presses "Escape"
      Then the outline is titled "Triage"
      When the user presses "Escape"
      Then the flows list shows "Triage" as "On"
      When the user presses "Escape"
      Then the flows are closed

  Rule: A node's settings

    Background:
      Given the MC has a flow "Triage" that is on
      And "Triage" runs "Slack message", then "Filter" labelled "Only bugs", then "Create issue"
      And the user opens the flow "Triage"

    Scenario: Changing a node's label
      When the user opens the node "Only bugs"
      And the user sets the node's "Label" to "Bugs only"
      Then the MC is asked to label the node "Bugs only"
      And the node's page is titled "2. Bugs only"

    Scenario: Clearing a node's label names it by its type
      When the user opens the node "Only bugs"
      And the user sets the node's "Label" to ""
      Then the MC is asked to clear the node's label
      And the node's page is titled "2. Filter"

    Scenario: A text setting is typed
      When the user opens the node "Only bugs"
      And the user sets the node's "Contains" to "bug"
      Then the node's setting "contains" is the text "bug"

    Scenario: A number setting is typed
      When the user opens the node "Only bugs"
      And the user sets the node's "Limit" to "20"
      Then the node's setting "limit" is the number 20

    Scenario: An on or off setting is toggled
      When the user opens the node "Only bugs"
      And the user toggles the node's "Ignore case"
      Then the node's setting "ignoreCase" is on

    Scenario: A choice setting is picked from its options
      When the user opens the node "Only bugs"
      And the user chooses "Any word" for the node's "Match"
      Then the node's setting "match" is the text "any"

    Scenario: A list setting is typed with commas between its entries
      When the user opens the node "Only bugs"
      And the user sets the node's "Channels" to "bugs, support"
      Then the node's setting "channels" is the list "bugs" and "support"

    Scenario: A list entry that holds a comma stays one entry
      Given the node "Only bugs" lists the channels "bugs, urgent" and "support"
      When the user opens the node "Only bugs"
      And the user adds "triage" to the list in the node's "Channels"
      Then the node's setting "channels" is the list "bugs, urgent", "support" and "triage"

    Scenario: A long text keeps its lines
      When the user opens the node "Only bugs"
      And the user sets the node's "Note" to "First line\nSecond line"
      Then the node's setting "note" holds two lines

    Scenario: A long text keeps the spaces it starts with
      When the user opens the node "Only bugs"
      And the user sets the node's "Note" to "  indented"
      Then the node's setting "note" is the text "  indented"

    Scenario: A setting that cannot be read is not sent
      When the user opens the node "Only bugs"
      And the user sets the node's "Limit" to "many"
      Then the status says "Limit takes a number."
      And the MC is not asked to change the node

  Rule: Building the graph

    Background:
      Given the MC has a flow "Triage" that is on
      And "Triage" runs "Slack message", then "Filter" labelled "Only bugs", then "Create issue"
      And the user opens the flow "Triage"

    Scenario: Adding a node found by searching the catalog
      When the user adds a node, searching for "summarize" and choosing "Summarize"
      Then the MC is asked to add a "ai.summarize" node to the right of the others
      And the node's page is titled "4. Summarize"

    Scenario: A node is offered only once the flow's nodes are known
      Given the MC is slow to send the nodes of "Triage"
      When the user opens the flow "Triage" again
      Then the outline does not offer to add a node
      When the MC sends the nodes of the flow
      Then the outline offers to add a node

    Scenario: Node types that arrive late fill the open catalog
      Given the MC is slow to list its node types
      When the user opens the flow "Triage" again
      And the user adds a node, searching for "summarize" before the types arrive
      Then the page says it is loading the node types
      When the MC lists its node types
      Then the choices offer "Summarize" and keep the search "summarize"
      And the choices leave out the node type "Filter"

    Scenario: A node added after the user moved on does not take over
      Given the MC is slow to add nodes
      When the user adds a node, searching for "summarize" and choosing "Summarize"
      And the user opens the node "Only bugs"
      And the MC finishes adding the node
      Then the flow "Triage" has a "Summarize" node
      And the node's page is titled "2. Only bugs"

    Scenario: Connecting two nodes offers only ports that fit
      Given "Triage" also has an unconnected "Summarize" node
      When the user opens the node "Summarize"
      And the user asks to connect the node
      Then the choices include "2. Only bugs · Matches → 4. Summarize · Text"
      And the choices include nothing into "1. Slack message"
      And the choices leave out "1. Slack message · Message → 4. Summarize · Text"
      When the user picks the connection "2. Only bugs · Matches → 4. Summarize · Text"
      Then the MC is asked to connect "Only bugs" to "Summarize"
      And the node's page lists the connection "2. Only bugs · Matches → 4. Summarize · Text"

    Scenario: Two nodes can feed one input
      Given "Triage" also has an unconnected "Summarize" node
      When the user opens the node "Create issue"
      And the user connects the node with "4. Summarize · Summary → 3. Create issue · Title"
      Then the node's page lists the connection "2. Only bugs · Matches → 4. Create issue · Title"
      And the node's page lists the connection "3. Summarize · Summary → 4. Create issue · Title"
      When the user asks to connect the node
      Then the choices leave out "2. Only bugs · Matches → 4. Create issue · Title"
      And the choices leave out "3. Summarize · Summary → 4. Create issue · Title"

    Scenario: A connection the MC refuses says why
      Given "Triage" also has an unconnected "Summarize" node
      And the MC refuses new connections as a loop
      When the user opens the node "Summarize"
      And the user connects the node with "4. Summarize · Summary → 3. Create issue · Title"
      Then the status says "Could not connect: that would make a loop"

    Scenario: Disconnecting two nodes
      When the user opens the node "Create issue"
      And the user disconnects "2. Only bugs · Matches → 3. Create issue · Title"
      Then the MC is asked to disconnect "Only bugs" from "Create issue"
      And the node's page says "Not connected."

    Scenario: A pick list keeps the user's choice when another choice goes
      Given "Triage" also has an unconnected "Summarize" node
      And "Only bugs" also feeds "Summarize"
      When the user opens the node "Only bugs"
      And the user asks to disconnect the node
      And the user moves to the connection from "Only bugs" to "Create issue"
      And the connection from "Slack message" to "Only bugs" is removed on another client
      And the user picks the selected choice
      Then the MC is asked to disconnect "Only bugs" from "Create issue"

    Scenario: Removing a node asks first
      When the user opens the node "Only bugs"
      And the user asks to remove the node and accepts
      Then the MC is asked to remove the node "Only bugs"
      And the outline lists "1. Slack message", "2. Create issue" in that order

    Scenario: A removal question for a node removed elsewhere is withdrawn
      When the user opens the node "Only bugs"
      And the user asks to remove the node
      And the node "Only bugs" is removed on another client
      Then the page no longer asks a question

    Scenario: A pick list for a node removed elsewhere closes
      When the user opens the node "Only bugs"
      And the user asks to connect the node
      And the node "Only bugs" is removed on another client
      Then the node's page says "This node is not in the flow."

  Rule: The picture

    Background:
      Given the MC has a flow "Triage" that is on
      And "Triage" runs "Slack message", then "Filter" labelled "Only bugs", then "Create issue"
      And the user opens the flow "Triage"

    Scenario: The picture is the MC's drawing of the flow
      When the user opens the picture
      Then the picture draws "Slack message --> Only bugs"

    Scenario: The picture follows changes made elsewhere
      When the user opens the picture
      And the flow gains a node "Summarize" on another client
      Then the picture draws "Summarize"

    Scenario: A picture the MC cannot draw says why and shows its source
      Given the MC cannot draw diagrams because "The drawing helper is not installed."
      When the user opens the picture
      Then the picture says "The drawing helper is not installed."
      And the picture draws "flowchart LR"
