# Sources:
#   vision.md and spec.md of the flows campaign (2026-12-01): "everything is nodes", the phone's outline
#   packages/contracts/src/flow.ts (flow, flowNode, flowEdge, flowRun, FlowNodeTypeSpec)
#   apps/desktop/shell/src/controllers/flows/mod.rs, which the phone shares (`Shell.state.flows`, the flows and flow:<id> streams,
#     flow.run.cancel, flow.run.decide, flow.setKeepTriggerValues)
#   packages/qml/HalC2/Mobile/FlowsScreen.qml, HomeScreen.qml, MobileShell.qml
#   packages/qml/HalC2/Bricks/FlowOutline.qml, js/flowOutline.js, NodeInspector.qml
#   packages/qml/HalC2/Bricks/FlowsPage.qml, NodeEditor.qml (touchTargets, pinchZoom, longPressAddMenu, tapToConnect)

@mobile
Feature: Flows on a phone
  A phone is too narrow for the node editor, so it shows a flow as an outline: its nodes listed
  in the order a run reaches them, each saying what feeds it, what it feeds and how it did in the
  latest run. Wires are made from pick lists instead of a drag, and a node's settings open in a
  sheet. A tablet wide enough for the desktop's layout gets the node editor itself, set up for
  fingers. What the two share with the desktop is in editor.feature.

  Background:
    Given a connected environment

  Rule: The phone lists the flows and shows one as an outline

    Scenario: The phone's home screen leads to the flows
      When the user taps Flows on the home screen
      Then the Flows page is shown

    Scenario: The phone's list of flows says when it is still loading
      Given the environment has flows "Triage"
      When the user opens the Flows page before the environment has listed its flows
      Then the Flows page says it is loading the flows
      When the environment lists its flows
      Then the Flows page lists "Triage"

    Scenario: The outline lists the nodes in the order a run reaches them
      Given the flow "Triage" has a "Post to Slack" node fed by a "Template" node fed by a "Manual trigger" node
      When the user opens the flow "Triage"
      Then the outline lists "Manual trigger, Template, Post to Slack"

    Scenario: Each node says what feeds it and what it feeds
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      When the user opens the flow "Triage"
      Then the "Template" node says "Input ‹ Manual trigger · Event"
      And the "Manual trigger" node says "Event › Template · Input"

    Scenario: An input with several feeders lists each in the order they run
      Given the flow "Triage" has a "Template" node fed by a "Manual trigger" node below a "Schedule" node
      When the user opens the flow "Triage"
      Then the "Template" node's feeders read "Input ‹ Schedule · Event, Input ‹ Manual trigger · Event"

    Scenario: Back from an open flow goes to the list of flows, and back again leaves it
      Given the user has the flow "Triage" open
      When the user goes back
      Then the Flows page lists "Triage"
      And the client no longer follows the flow "Triage"
      When the user goes back
      Then the home screen is shown

  Rule: The phone edits a flow from lists and sheets

    Scenario: "Connect…" only offers the ends that fit
      Given the flow "Triage" has a "Manual trigger" node, a "Template" node and a "Post to Slack" node
      And the user has the flow "Triage" open
      When the user asks to connect the "Post to Slack" node's "Text" input
      Then the user is offered "Template · Text"

    Scenario: "Connect…" offers an input that is already fed, but no pair already joined
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the flow "Triage" has a "Schedule" node
      And the user has the flow "Triage" open
      When the user asks to connect the "Template" node's "Input" input
      Then the user is offered "Schedule · Event"

    @backlog-mobile
    Scenario: A node's settings open in a sheet, and back closes it
      Given the flow "Triage" has a "Template" node
      And the user has the flow "Triage" open
      When the user taps the "Template" node
      Then the node's settings are shown
      When the user goes back
      Then the node's settings are not shown
      And the flow "Triage" is open in the editor

    Scenario: The user removes a node from its menu
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the user has the flow "Triage" open
      When the user removes the "Template" node from its menu
      Then the editor shows the nodes "Manual trigger"
      And the editor shows 0 wires

    Scenario: The user runs a flow from one node
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the user has the flow "Triage" open
      When the user runs the flow from the "Template" node
      Then the MC is asked to run "Triage" from the "Template" node

    Scenario: The user stops a flow keeping its trigger's values from its menu
      Given the flow "Triage" has a "Manual trigger" node wired to a "Template" node
      And the user has the flow "Triage" open
      When the user stops the open flow keeping its trigger's values
      Then the MC is asked to stop "Triage" keeping its trigger's values

  Rule: A run waiting on a proposal is decided on the phone

    Scenario: The user approves a proposal a run waits on
      Given the flow "Triage" has a run waiting on the proposal "Close issue 12"
      And the user has the flow "Triage" open
      Then the proposal "Close issue 12" is shown
      When the user approves the proposal
      Then the MC is asked to approve that proposal
      And no proposal is shown

    Scenario: The user rejects a proposal a run waits on
      Given the flow "Triage" has a run waiting on the proposal "Close issue 12"
      And the user has the flow "Triage" open
      Then the proposal "Close issue 12" is shown
      When the user rejects the proposal
      Then the MC is asked to reject that proposal
      And no proposal is shown

  Rule: A tablet gets the node editor, set up for fingers

    Scenario: The tablet's node editor takes touch
      Given the window is a tablet's
      And the user has the flow "Triage" open
      Then the node editor is shown
      And the node editor has bigger sockets, pinch zoom, long press for the add menu and tap to connect
