# Sources:
#   packages/contracts/src/plugin.ts (PluginContributions: flows, nodeTypes)
#   packages/contracts/src/flow.ts (FlowOwner, FlowHold, flowNode origin/overrides/hidden)
#   packages/contracts/src/rpc.ts (flow.node.reset, flow.reset, flow.duplicate, flow.run.decide)
#   apps/server-ex/lib/hal_c2/flows/nodes/proposal.ex (proposal and decision; a wait that outlives a restart)
#   apps/server-ex/lib/hal_c2/flows/live.ex (a run waiting on a proposal gives up its flow's turn)
#   apps/server-ex/lib/hal_c2/flows/nodes/control.ex (forEach, lock and filter)
#   apps/server-ex/lib/hal_c2/flows/nodes/steps.ex (HalC2.Flows.Nodes.AgentRun: the report it asks for)
#   apps/server-ex/lib/hal_c2/flows/nodes/effects.ex (HalC2.Flows.Nodes.GitHubComment: the GitHub write)
#   apps/server-ex/lib/hal_c2/plugins/package.ex (contributes.flows, contributes.nodeTypes)
#   apps/server-ex/lib/hal_c2/plugins.ex (node_types/0: the running plugins' node types)
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (HalC2.Plugins.Extension node_types/0)
#   apps/server-ex/lib/hal_c2/flows/nodes/steps.ex (HalC2.Flows.Nodes.Setting: the setting node)
#   apps/server-ex/lib/hal_c2/flows/overrides.ex (overrides, hidden, rebase, reset, conflicts)
#   apps/server-ex/prop/hal_c2/flow_overrides_prop_test.exs (the rebase laws)
#   plugins/planner/plugin.json, plugins/planner/mc/planner.ex (actions, @default_actions)
#   apps/server-ex/lib/hal_c2/plugins/host.ex (watch_flow/2: a plugin hears its flow change)
#   features/planning/planner.feature (the planner's actions, which its shipped flow keeps)

Feature: Plugins made of flows, and the user's changes to them
  A plugin can ship node types and flows. Its node types are there while it runs; its
  flows are listed beside the user's, owned by the plugin. The user can change a
  plugin's flow like any other, and the MC remembers what they changed, so a new
  version of the plugin keeps their changes. When an update cannot keep a change, the
  flow waits, saying why, until the user resets what the update no longer fits. The
  way back is always there: reset one node, reset the whole flow, or take a copy the
  plugin never touches.

  Background:
    Given a connected environment

  @mc
  Rule: A plugin offers node types while it runs

    Scenario: A running plugin's node types are named for the plugin
      Given a plugin "typer" whose package declares the node type "echo"
      When the user enables the plugin "typer"
      Then the node type "typer.echo" is offered by the plugin "typer"

    Scenario: A plugin's node types go when it is turned off
      Given the plugin "typer" offering the node type "echo" is running
      When the user disables the plugin "typer"
      Then no node type "typer.echo" is offered

    Scenario: A node type the package does not declare is not offered
      Given a plugin "typer" whose code offers the node type "hidden" without declaring it
      When the user enables the plugin "typer"
      Then no node type "typer.hidden" is offered

    Scenario: A node type asks for no more than the plugin declared for it
      Given a plugin "typer" whose package declares the node type "echo" needing "agentTools"
      And its code says the node type "echo" needs "agentTools" and "slack:write"
      When the user enables the plugin "typer" accepting "agentTools"
      Then the node type "typer.echo" needs only "agentTools"

    Scenario: A package declaring a node type that needs a permission it does not ask for is refused
      Given a plugin "greedy" whose package declares the node type "post" needing "slack:write"
      And the package asks for no "slack:write" permission
      When the MC looks for plugins
      Then the plugin "greedy" is listed as not loading, naming "slack:write"

    Scenario: A package shipping a flow file that is not there is refused
      Given a plugin "shipper" whose package ships the flow "actions" from a file that is not there
      When the MC looks for plugins
      Then the plugin "shipper" is listed as not loading, naming the flow "actions"

    Scenario: A package shipping a flow whose own edges make a loop is refused
      Given a plugin "shipper" whose package ships the flow "actions" with edges that make a loop
      When the MC looks for plugins
      Then the plugin "shipper" is listed as not loading, naming the flow "actions" and its file

  @mc
  Rule: What a plugin ships is listed for the user to accept

    Scenario: The plugin listing names the flows and node types a plugin ships
      Given a plugin "shipper" whose package ships the flow "actions" and the node type "action"
      When the user lists the MC's plugins
      Then the plugin "shipper" lists the flow "Actions" and the node type "Action"

  @mc
  Rule: A plugin's flows are listed beside the user's

    Scenario: Enabling a plugin lists the flows it ships, owned by it
      Given a plugin "shipper" whose package ships the flow "actions"
      When the user enables the plugin "shipper"
      Then the flow "plugin:shipper:actions" is listed, owned by the plugin "shipper"
      And every node and edge of it came from the plugin

    Scenario: A plugin's flow waits while the plugin is off
      Given the plugin "shipper" with its flow "actions" turned on
      When the user disables the plugin "shipper"
      Then the flow "plugin:shipper:actions" is held because the plugin is off
      And the flow "plugin:shipper:actions" does not run when its trigger fires

    Scenario: A plugin's flow is no longer held once the plugin is back
      Given the flow "plugin:shipper:actions" held because the plugin "shipper" is off
      When the user enables the plugin "shipper"
      Then the flow "plugin:shipper:actions" is not held

    Scenario: A flow with a node whose type no running plugin offers waits, naming the type
      Given the user's flow "Echoes" with a node of type "typer.echo"
      When the user disables the plugin "typer"
      Then the flow "Echoes" is held because the node type "typer.echo" is missing

    Scenario: A plugin's flow whose own wire joins ports that do not fit waits, naming the wire
      Given a plugin "shipper" whose package ships the flow "actions" with a wire from an event to a text
      When the user enables the plugin "shipper"
      Then the flow "plugin:shipper:actions" is held because a wire does not fit
      And the reason names the plugin's wire

    Scenario: Removing a plugin removes the flows it shipped and leaves the user's copies
      Given the plugin "shipper" with its flow "actions"
      And the user duplicated the flow "plugin:shipper:actions" as "My actions"
      When the user removes the plugin "shipper"
      Then no flow "plugin:shipper:actions" is listed
      And the flow "My actions" is listed

    Scenario: A plugin removed while the MC was down takes its flows with it as the MC starts
      Given the plugin "shipper" with its flow "actions"
      And the user duplicated the flow "plugin:shipper:actions" as "My actions"
      When the plugin "shipper" is removed while the MC is down
      Then no flow "plugin:shipper:actions" is listed
      And the flow "My actions" is listed

  @mc
  Rule: The MC remembers what the user changed on a plugin's flow

    Scenario: Changing a plugin's node records what was changed
      Given the plugin "shipper" with its flow "actions"
      When the user sets the prompt of the node "ask" in the flow "plugin:shipper:actions" to "Be brief."
      Then the node "ask" records that its setting "prompt" was changed by the user

    Scenario: Moving or renaming a plugin's node is a change too
      Given the plugin "shipper" with its flow "actions"
      When the user renames the node "ask" in the flow "plugin:shipper:actions" to "Ask briefly"
      And the user moves the node "ask" in the flow "plugin:shipper:actions"
      Then the node "ask" records that its "label" and "position" were changed by the user

    Scenario: Removing a plugin's node hides it, and an update does not bring it back
      Given the plugin "shipper" with its flow "actions"
      When the user removes the node "ask" from the flow "plugin:shipper:actions"
      And the plugin "shipper" is updated to a version that changes the node "ask"
      Then the node "ask" is hidden in the flow "plugin:shipper:actions"

    Scenario: A plugin's update keeps what the user changed and takes the rest
      Given the plugin "shipper" with its flow "actions"
      And the user set the prompt of the node "ask" in the flow "plugin:shipper:actions" to "Be brief."
      When the plugin "shipper" is updated to a version that changes the node "ask"'s model and prompt
      Then the node "ask" has the prompt "Be brief." and the update's model

    Scenario: Nodes and edges the user added survive a plugin's update
      Given the plugin "shipper" with its flow "actions"
      And the user added a template node joined to the node "ask"
      When the plugin "shipper" is updated
      Then the template node and its edge are still in the flow "plugin:shipper:actions"

    Scenario: An update that drops a node the user changed holds the flow with the reason
      Given the plugin "shipper" with its flow "actions"
      And the user set the prompt of the node "ask" in the flow "plugin:shipper:actions" to "Be brief."
      When the plugin "shipper" is updated to a version without the node "ask"
      Then the flow "plugin:shipper:actions" is held because an override conflicts
      And the reason names the node "ask"

    Scenario: Resetting the node the update dropped lets the flow run again
      Given the flow "plugin:shipper:actions" held because the update dropped the changed node "ask"
      When the user resets the node "ask"
      Then the node "ask" is gone from the flow "plugin:shipper:actions"
      And the flow "plugin:shipper:actions" is not held

  @mc
  Rule: The way back from the user's changes

    Scenario: Resetting a node puts back what the plugin ships
      Given the plugin "shipper" with its flow "actions"
      And the user set the prompt of the node "ask" in the flow "plugin:shipper:actions" to "Be brief."
      When the user resets the node "ask"
      Then the node "ask" has the plugin's prompt
      And the node "ask" records no changes

    Scenario: Resetting a hidden node brings it back with its edges
      Given the plugin "shipper" with its flow "actions"
      And the user removed the node "ask" from the flow "plugin:shipper:actions"
      When the user resets the node "ask"
      Then the node "ask" is shown in the flow "plugin:shipper:actions" with the plugin's edges

    Scenario: Resetting a flow forgets every change, the user's nodes included
      Given the plugin "shipper" with its flow "actions"
      And the user changed the node "ask" and added a template node
      When the user resets the flow "plugin:shipper:actions"
      Then the flow "plugin:shipper:actions" is as the plugin ships it

    Scenario: Only a plugin's flow can be reset
      Given the user's flow "Triage"
      When the user resets the flow "Triage"
      Then the reset is refused because the flow is the user's own

    Scenario: Duplicating a plugin's flow gives the user a copy of their own
      Given the plugin "shipper" with its flow "actions"
      And the user set the prompt of the node "ask" in the flow "plugin:shipper:actions" to "Be brief."
      When the user duplicates the flow "plugin:shipper:actions" as "My actions"
      Then the flow "My actions" is the user's, turned off, with the node "ask" prompting "Be brief."
      And a plugin update leaves the flow "My actions" as it was

  @mc
  Rule: A plugin's flow reads its plugin's settings when it runs

    Scenario: A setting node hands on the plugin's setting as it is when the flow runs
      Given the plugin "shipper" with the setting "budget" at 10 ships a flow reading it
      When the user saves 25 as the plugin's "budget"
      And the flow "plugin:shipper:actions" runs
      Then the setting node hands on 25
      And the setting node's config names only the key "budget"

    Scenario: A setting node in the user's own flow fails and says why
      Given the user's flow "Mine" with a setting node reading "budget"
      When the flow "Mine" runs
      Then the setting node fails with "only runs in a plugin's flow"

    Scenario: A setting node does not hand on a secret
      Given the plugin "shipper" with the secret setting "token" ships a flow reading it
      When the flow "plugin:shipper:actions" runs
      Then the setting node fails with "secret"

  # A GitHub watch is the `trigger.github` node: "A GitHub issue that opens starts the
  # flow once, however often GitHub is polled" in flows.feature says what this Rule did.
  @mc
  Rule: Agent pipelines share their nodes

    Scenario: An agent's report that does not fit the node's schema goes back to the agent
      Given a flow whose agent node asks for a report with a "verdict" field
      When the agent reports without a "verdict"
      Then the agent is told what is missing in the same thread
      And the node waits for a report that fits

    Scenario: A proposal waits for a person and survives an MC restart
      Given a flow whose agent node feeds a proposal
      When the agent proposes "Close issue 12"
      And the MC restarts
      Then the run still waits on the proposal "Close issue 12"

    # A run waiting on a person does not hold back the flow's later runs; a lock is how
    # a flow keeps runs apart.
    Scenario: Runs of one flow wait on their proposals at once
      Given a flow that proposes what it is given
      When it runs for "Close issue 12" and for "Close issue 13"
      Then both runs wait on their proposals at once
      When the person approves the first and rejects the second
      Then the first goes on approved and the second rejected

    Scenario Outline: A proposal's decision goes on as the person chose
      Given a run waiting on the proposal "Close issue 12"
      When the person <decides> the proposal
      Then the decision output carries "<decision>"

      Examples:
        | decides  | decision |
        | approves | approved |
        | rejects  | rejected |

    Scenario: A proposal set to apply goes on without waiting
      Given a flow whose proposal node applies what is proposed
      When the agent proposes "Close issue 12"
      Then the decision output carries "approved" without waiting for a person

    Scenario: For each runs its node once per item, at most N at a time
      Given a flow with a for-each node limited to 2 at a time over five issues
      When the flow runs
      Then each issue is handled once
      And no more than 2 are handled at once

    Scenario: A lock lets one run per key through at a time
      Given two flows with a lock on the issue number
      When a run of each for issue 12 arrives together
      Then the second waits until the first is done

    # Shown on a client as the run's node error (editor.feature, tui.feature); the
    # TUI runs it against a fake MC that gives the answer.
    @desktop @mobile @tui @backlog-desktop @backlog-mobile
    Scenario: Runs that would each wait on the other's key fail the one closing the loop
      Given two flows taking the keys "a" and "b" in opposite orders
      When a run of each holds its first key
      Then the run that would wait on the other fails with "Waiting for a would never end: the run holding it waits for b, which this run holds."
      And the other run goes on and completes

    # Shown on a client as the editor's refusal (editor.feature, tui.feature); the
    # TUI runs it against a fake MC that gives the answer.
    @desktop @mobile @tui @backlog-desktop @backlog-mobile
    Scenario: For each does not run a lock
      Given a flow with a for-each node
      When the user sets the for each to run a lock for each item
      Then the request is refused with "A lock holds for the run; put it before the for each."

    Scenario: A filter passes on only what matches
      Given a flow with a filter keeping issues labelled "bug"
      When the flow runs over issues labelled "bug" and "docs"
      Then only the issue labelled "bug" goes on

    Scenario: A filter that keeps nothing skips what it feeds
      Given a flow with a filter keeping issues labelled "bug"
      When the flow runs over issues labelled "docs"
      Then nothing goes on past the filter

    Scenario: A GitHub write comments on the issue it is given
      Given a flow ending in a GitHub write that comments
      When the flow runs for issue 12
      Then issue 12 has the comment

    Scenario: A GitHub write comments on the pull request it is given
      Given a flow ending in a GitHub write that comments on pull requests
      When the flow runs for pull request 7
      Then pull request 7 has the comment

  @mc @plugin-planner
  Rule: The planner's actions are a flow it ships

    Scenario: The planner ships its actions as one flow
      Given the planner is enabled
      Then the flow "plugin:planner:actions" is listed
      And it has a node for each of the planner's actions

    Scenario: Changing an action's prompt in the planner's settings changes its node
      Given the planner is enabled
      When the user sets the prompt of the planner's action "validate" to "Check it twice."
      Then the node "validate" in the flow "plugin:planner:actions" prompts "Check it twice."
      And the node "validate" records that its setting "prompt" was changed by the user

    Scenario: Resetting an action's prompt resets its node
      Given the user changed the prompt of the planner's action "validate"
      When the user resets the planner's action "validate"
      Then the node "validate" has the planner's prompt and records no changes

    Scenario: Actions the user changed before the flow existed are kept as their changes
      Given the planner's settings hold a changed prompt for the action "validate"
      When the MC starts with the planner enabled
      Then the node "validate" in the flow "plugin:planner:actions" has that prompt as the user's change

    # The MC steps prove the page's topic hears the change; no client runner
    # renders the Planner page against the MC's flow yet.
    @desktop @mobile @tui @backlog-desktop @backlog-mobile @backlog-tui
    Scenario: A label changed on the actions flow's canvas shows on the Planner page
      Given the planner is enabled
      And the Planner page is open
      When the user renames the node "validate" in the flow "plugin:planner:actions" to "Double-check"
      Then the Planner page offers the action "Double-check"

  @desktop @mobile
  Rule: The editor shows what the user changed on a plugin's flow

    Scenario: A plugin's node looks different from the user's own
      Given the flow "plugin:shipper:actions" open in the editor
      Then the node "ask" shows that it came from the plugin "shipper"

    Scenario: A changed setting shows the plugin's value beside the user's
      Given the user set the prompt of the node "ask" in the flow "plugin:shipper:actions" to "Be brief."
      When the user inspects the node "ask"
      Then the prompt shows "Be brief." with the plugin's prompt as a ghost beside it

    Scenario: The user resets one node from the editor
      Given the user changed the node "ask" in the flow "plugin:shipper:actions"
      When the user resets the node "ask" from the editor
      Then the node "ask" shows no changes

    Scenario: A held flow says why in the editor
      Given the flow "plugin:shipper:actions" held because an override conflicts
      When the user opens it in the editor
      Then the editor says why it is held and offers to reset the node it names

    Scenario: The user resets a plugin's flow from the editor
      Given the user changed the node "ask" in the flow "plugin:shipper:actions"
      When the user resets the flow from the editor
      Then no node of the flow shows changes

    Scenario: The user duplicates a plugin's flow from the editor
      Given the flow "plugin:shipper:actions" open in the editor
      When the user duplicates the flow from the editor as "Mine"
      Then the editor opens the user's flow "Mine"

    Scenario: Accepting a plugin names the flows and node types it ships
      Given a plugin "shipper" waiting for the user to accept it
      When the user looks at what it asks for
      Then it names the flow "Actions" and the node type "Action"
