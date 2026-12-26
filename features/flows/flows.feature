# Sources:
#   packages/contracts/src/flow.ts (flow, flowNode, flowEdge, flowRun, FlowNodeTypeSpec)
#   packages/contracts/src/rpc.ts (flow.nodeTypes, flow.create, flow.rename, flow.delete,
#     flow.setEnabled, flow.setKeepTriggerValues, flow.node.add, flow.node.update,
#     flow.node.move, flow.node.remove,
#     flow.edge.connect, flow.edge.disconnect, flow.runNow, flow.run.cancel, flow.run.value,
#     flow.mermaid)
#   apps/server-ex/lib/hal_c2/flows.ex, apps/server-ex/lib/hal_c2/flows/*.ex
#   apps/server-ex/lib/hal_c2/space.ex (the stream template a flow copies)
#   apps/server-ex/lib/hal_c2/scheduled_tasks.ex (the timer behind trigger.schedule,
#     beside its page target; a scheduled task is one of these flows)
#   apps/server-ex/lib/hal_c2/plugins.ex (the Slack fan-out flows listen on, topics)
#   apps/server-ex/lib/hal_c2/mcp.ex (tools a flow offers agents)
#   apps/server-ex/lib/hal_c2/orchestration.ex (dispatch_once: one run per trigger key)
#   apps/server-ex/lib/hal_c2/github.ex (the one way the MC runs gh, behind its rate-limit gate)
#   apps/server-ex/lib/hal_c2/pull_requests.ex (host_plugin_on?: the github plugin's switch)
#   plugins/planner/plugin.json (actions: the hand-made flow this generalises)

Feature: Flows the user builds from nodes
  A flow is a graph of nodes joined by edges. Triggers start it; each node takes what
  its inputs carry, does one thing and passes its outputs on. A flow lives on one MC,
  and every client following it sees each edit and each run as it happens. Each run
  leaves a record of what every node did.

  Background:
    Given a connected environment

  @mc
  Rule: The user builds a flow

    Scenario: A new flow is listed and starts turned off
      When the user creates the flow "Triage"
      Then the flow "Triage" is listed
      And the flow "Triage" is turned off

    Scenario: The user renames a flow
      Given the flow "Triage"
      When the user renames the flow "Triage" to "Inbox triage"
      Then the flow "Inbox triage" is listed
      And no flow "Triage" is listed

    Scenario: The user deletes a flow, and its nodes and runs go with it
      Given the flow "Triage" with a manual trigger connected to a template
      And the flow "Triage" has run once
      When the user deletes the flow "Triage"
      Then no flow "Triage" is listed
      And nothing is left of the flow "Triage"

    Scenario: The catalog says what each node type takes, gives and can be set to
      When the user lists the node types
      Then the catalog has these node types
        | type             | role   |
        | trigger.manual   | source |
        | trigger.schedule | source |
        | trigger.slack    | source |
        | trigger.github   | source |
        | trigger.turn     | source |
        | trigger.page     | source |
        | trigger.mcpTool  | source |
        | tool.answer      | sink   |
        | text.template    | step   |
        | agent.run        | step   |
        | agent.send       | step   |
        | slack.post       | sink   |
        | page.write       | sink   |
        | image.generate   | step   |
        | topic.publish    | sink   |
        | state.read       | step   |
        | state.write      | sink   |
      And each node type names its inputs, outputs and settings with their types

    Scenario: A flow's nodes and edges reach every client following it
      Given the flow "Triage" with a manual trigger connected to a template
      When another client follows the flow "Triage"
      Then it sees both nodes, where they were placed, and the edge between them

    Scenario: A node of a type the MC does not know is refused
      Given the flow "Triage"
      When the user adds a node of the type "nowhere.nothing" to "Triage"
      Then the node is refused because its type is unknown
      And the flow "Triage" has no nodes

    Scenario: Nodes the user drops stay where they were dropped
      Given the flow "Triage" with a manual trigger connected to a template
      When the user drops both nodes of "Triage" somewhere else at once
      Then both nodes are where they were dropped

    Scenario: Changing one of a node's settings keeps the others
      Given the flow "Triage" with a template "Hello {{name}}" named "Greeting"
      When the user renames the node "Greeting" to "Welcome"
      And the user sets the node's template to "Hi {{name}}"
      Then the node "Welcome" has the template "Hi {{name}}"

    Scenario: Removing a node removes the edges that touch it
      Given the flow "Triage" with a manual trigger connected to a template
      When the user removes the template from "Triage"
      Then the flow "Triage" has one node and no edges

    Scenario Outline: An edge that cannot carry data is refused with its reason
      Given the flow "Triage" with a manual trigger connected to a template
      And a page writer in "Triage"
      When the user connects <from> to <to>
      Then the edge is refused because <reason>

      Examples:
        | from                              | to                               | reason                    |
        | the trigger's event               | the page writer's page           | the types differ          |
        | the template's text               | the template's variables         | it would make a loop      |
        | the template's "nowhere" output   | the page writer's text           | the port is not there     |
        | a node that is not in the flow    | the page writer's text           | the node is not there     |

    Scenario: Two nodes can feed the same input
      Given the flow "Triage" with a manual trigger connected to a template
      And a second template in "Triage"
      When the user connects the second template's text to the first template's variables
      Then the first template's variables come from both the trigger and the second template

    Scenario: Connecting the same ports again keeps the one edge
      Given the flow "Triage" with a manual trigger connected to a template
      When the user connects the trigger's event to the template's variables
      Then the flow "Triage" has two nodes and one edge
      And the connect answers the edge that was already there

    Scenario: The user disconnects an edge
      Given the flow "Triage" with a manual trigger connected to a template
      When the user disconnects the edge between them
      Then the flow "Triage" has two nodes and no edges

    Scenario: A flow is drawn as a Mermaid picture
      Given the flow "Triage" with a manual trigger connected to a template
      When the user asks for the flow "Triage" as Mermaid
      Then the Mermaid has both nodes and an arrow from the trigger to the template

  @mc
  Rule: A run leaves a record of what each node did

    Scenario: Running a flow records each node's outcome
      Given the flow "Greeter" with a manual trigger, a template "Hello {{name}}" and a state writer
      When the user runs "Greeter" now with the name "Ada"
      Then the run ends completed
      And every node of the run is completed
      And the template's preview is "Hello Ada"

    Scenario: A node's whole output can be fetched after the run
      Given the flow "Greeter" with a manual trigger, a template "Hello {{name}}" and a state writer
      And "Greeter" has run with the name "Ada"
      When the user asks for the template's text in that run
      Then they get the text "Hello Ada"

    Scenario: A long output is cut in the run's preview, not in its value
      Given the flow "Greeter" with a manual trigger, a template "Hello {{name}}" and a state writer
      When the user runs "Greeter" now with a name 5000 characters long
      Then the template's preview is at most 2 KB
      And the template's whole text can still be fetched

    Scenario: A node that fails stops only what depends on it
      Given the flow "Split" where a manual trigger feeds a template and a node that fails
      And a state writer after the node that fails
      When the user runs "Split" now
      Then the run ends failed
      And the template is completed
      And the node that fails is failed with its reason
      And the state writer is skipped

    Scenario: A step fed by two triggers runs on whichever fired
      Given the flow "Either" where a schedule and a manual trigger both feed a template
      When the user runs "Either" now
      Then the run ends completed
      And the schedule is skipped
      And the template is completed

    Scenario: A branch off a trigger that did not fire is skipped
      Given the flow "Branches" where a schedule feeds a template and a manual trigger feeds a state writer
      When the user runs "Branches" now
      Then the run ends completed
      And the template is skipped
      And the state writer is completed

    Scenario: The MC keeps only a flow's last 20 runs
      Given the flow "Greeter" has run 21 times
      Then the flow "Greeter" keeps 20 runs
      And its first run is gone

    Scenario: Triggers that arrive while a run is going wait, and run once together
      Given the flow "Slow" whose run waits until it is let go
      And a run of "Slow" is going
      When "Slow" is triggered three more times
      And the going run is let go
      Then "Slow" has run twice

    Scenario: The user cancels a running run
      Given the flow "Slow" whose run waits until it is let go
      And a run of "Slow" is going
      When the user cancels that run
      Then the run ends cancelled
      And the node that was waiting is cancelled

    Scenario: Turning a flow off cancels its run and stops its triggers
      Given the flow "Slow" whose run waits until it is let go
      And "Slow" is turned on
      And a run of "Slow" is going
      When the user turns "Slow" off
      Then the run ends cancelled
      And the flow "Slow" is turned off

    Scenario: A run the MC restarted during ends failed with that reason
      Given the flow "Slow" whose run waits until it is let go
      And a run of "Slow" is going
      When the MC restarts
      Then the run ends failed with "The MC restarted during this run."

  @mc
  Rule: Triggers start a flow

    Scenario: A scheduled flow runs on its cadence and not while it is turned off
      Given the flow "Digest" with a schedule trigger every hour and a state writer
      When the user turns "Digest" on
      Then "Digest" is scheduled to run within the hour
      When the user turns "Digest" off
      Then "Digest" is not scheduled to run

    Scenario: A scheduled flow's run is recorded as started by its schedule
      Given the flow "Digest" with a schedule trigger every hour and a state writer
      And "Digest" is turned on
      When the schedule of "Digest" comes due
      Then "Digest" has run once, started by its schedule
      And the scheduled task of "Digest" records its run as succeeded

    Scenario: A Slack mention starts the flow once, even when Slack delivers it again
      Given Slack is connected
      And the flow "Ask" with a Slack mention trigger and a state writer
      And "Ask" is turned on
      When Slack delivers the same mention twice
      Then "Ask" has run once
      And the run's trigger names the mention

    Scenario: A Slack mention delivered again after its run was pruned starts no second run
      Given Slack is connected
      And the flow "Ask" with a Slack mention trigger and a state writer
      And "Ask" is turned on
      When Slack delivers a mention
      And the user runs "Ask" now 20 times
      And Slack delivers the same mention again
      Then "Ask" keeps 20 runs, none of them for the mention

    Scenario: A flow that is turned off does not hear Slack
      Given Slack is connected
      And the flow "Ask" with a Slack mention trigger and a state writer
      When Slack delivers a mention
      Then "Ask" has not run

    Scenario: A GitHub issue that opens starts the flow once, however often GitHub is polled
      Given GitHub repository "acme/widgets" is empty
      And the flow "Triage" with a GitHub trigger on "acme/widgets" and a state writer
      And "Triage" is turned on
      And GitHub is polled
      When issue 1 "Crash on start" opens in "acme/widgets"
      And GitHub is polled
      And GitHub is polled
      Then "Triage" has run once
      And the run's trigger names the opened issue
      And the run's GitHub text is "Issue #1 opened in acme/widgets: Crash on start"

    Scenario: Turning a GitHub flow on does not start it for issues that already exist
      Given GitHub repository "acme/widgets" has issue 1 "Old crash"
      And the flow "Triage" with a GitHub trigger on "acme/widgets" and a state writer
      When the user turns "Triage" on
      And GitHub is polled
      Then "Triage" has not run

    Scenario: A GitHub trigger watching a label starts the flow only for that label
      Given GitHub repository "acme/widgets" has issue 1 "Crash on start"
      And the flow "Bugs" with a GitHub trigger on "acme/widgets" for the label "bug" and a state writer
      And "Bugs" is turned on
      And GitHub is polled
      When issue 1 in "acme/widgets" gains the label "tidy-up"
      And GitHub is polled
      Then "Bugs" has not run
      When issue 1 in "acme/widgets" gains the label "bug"
      And GitHub is polled
      Then "Bugs" has run once
      And the run's GitHub text is "Issue #1 in acme/widgets gained the label bug: Crash on start"

    # GitHub reports a label set as an item opens as added, apart from the opening,
    # so the flow runs for each; nothing merges them into one run.
    Scenario: An issue opened with a label starts the flow for the opening and again for the label
      Given GitHub repository "acme/widgets" is empty
      And the flow "Triage" with a GitHub trigger on "acme/widgets" and a state writer
      And "Triage" is turned on
      And GitHub is polled
      When issue 1 "Crash on start" opens in "acme/widgets" with the label "bug"
      And GitHub is polled
      And GitHub is polled
      Then "Triage" has run for the opening of issue 1 and for its label "bug"

    Scenario: A comment on a pull request starts the flow with the comment
      Given GitHub repository "acme/widgets" has pull request 2 "Fix the crash"
      And the flow "Reviews" with a GitHub trigger on "acme/widgets" and a state writer
      And "Reviews" is turned on
      And GitHub is polled
      When someone comments "Looks good to me" on number 2 in "acme/widgets"
      And GitHub is polled
      Then "Reviews" has run once
      And the run's GitHub text is "New comment on pull request #2 in acme/widgets: Looks good to me"

    # GitHub lists more rows changed in one second than fit a page a page at a time,
    # by page number, so a row deleted above moves the rest up a place between asks.
    Scenario: A comment deleted while GitHub is polled hides no other comment
      Given GitHub repository "acme/widgets" has pull request 2 "Fix the crash"
      And GitHub lists 2 rows a page
      And the flow "Reviews" with a GitHub trigger on "acme/widgets" and a state writer
      And "Reviews" is turned on
      And GitHub is polled
      When 5 comments are made on number 2 in "acme/widgets" in one second
      And GitHub is polled while the oldest comment is deleted as the second page is asked
      Then "Reviews" has run for each of the 5 comments

    Scenario: Two flows watching one repository share its polls
      Given GitHub repository "acme/widgets" is empty
      And the flow "Triage" with a GitHub trigger on "acme/widgets" and a state writer
      And the flow "Digest" with a GitHub trigger on "acme/widgets" and a state writer
      And "Triage" is turned on
      And "Digest" is turned on
      And GitHub is polled
      When issue 1 "Crash on start" opens in "acme/widgets"
      And GitHub is polled
      Then "Triage" has run once
      And "Digest" has run once
      And GitHub was asked about "acme/widgets" 2 times

    Scenario: A GitHub flow turned off and back on resumes from now
      Given GitHub repository "acme/widgets" is empty
      And the flow "Triage" with a GitHub trigger on "acme/widgets" and a state writer
      And "Triage" is turned on
      And GitHub is polled
      When the user turns "Triage" off
      And issue 1 "While you were away" opens in "acme/widgets"
      And the user turns "Triage" on
      And GitHub is polled
      Then "Triage" has not run
      When issue 2 "Fresh crash" opens in "acme/widgets"
      And GitHub is polled
      Then "Triage" has run once

    Scenario: The MC restarting does not start a GitHub flow again for the same issue
      Given GitHub repository "acme/widgets" is empty
      And the flow "Triage" with a GitHub trigger on "acme/widgets" and a state writer
      And "Triage" is turned on
      And GitHub is polled
      And issue 1 "Crash on start" opens in "acme/widgets"
      And GitHub is polled
      And "Triage" has run once
      When the MC restarts
      And GitHub is polled
      Then "Triage" has run once

    Scenario: GitHub being unreachable shows on the flow until it answers again
      Given GitHub repository "acme/widgets" is empty
      And the flow "Triage" with a GitHub trigger on "acme/widgets" and a state writer
      And "Triage" is turned on
      When GitHub cannot be reached
      And GitHub is polled
      Then the flow "Triage" says why GitHub cannot be reached
      And "Triage" has not run
      When GitHub can be reached again
      And GitHub is polled
      Then the flow "Triage" no longer says why GitHub cannot be reached

    Scenario: A flow offers a tool to agents and answers with its result
      Given the flow "Lookup" with a tool trigger "lookup_owner", a template "Owner of {{path}}" and a tool answer
      And "Lookup" is turned on
      When an agent calls the tool "lookup_owner" with the path "src/app.ts"
      Then the agent gets "Owner of src/app.ts"

    Scenario: A flow's tool goes away when the flow is turned off
      Given the flow "Lookup" with a tool trigger "lookup_owner", a template "Owner of {{path}}" and a tool answer
      And "Lookup" is turned on
      When the user turns "Lookup" off
      Then agents are not offered the tool "lookup_owner"

    Scenario: A turn trigger starts its flow when a turn ends in its project
      Given a project "Demo"
      And the flow "After turn" with a turn trigger in "Demo" and a state writer
      And "After turn" is turned on
      When a turn in "Demo" ends completed with "All tests pass."
      Then "After turn" has run once with the text "All tests pass."

    Scenario: A flow that does not keep its trigger's values hands them on but stores none
      Given a project "Demo"
      And the flow "After turn" with a turn trigger in "Demo" and a state writer
      And "After turn" does not keep its trigger's values
      And "After turn" is turned on
      When a turn in "Demo" ends completed with "Our launch date is secret."
      Then "After turn" has run once with the text "Our launch date is secret."
      And that run of "After turn" stored nothing of "Our launch date is secret."
      And the turn trigger's text in that run of "After turn" shows as not kept

    Scenario: A flow that does not keep its trigger's values stores no text built from them
      Given a project "Demo"
      And the flow "After turn" with a turn trigger in "Demo", a template "They said: {{value}}" and a state writer
      And "After turn" does not keep its trigger's values
      And "After turn" is turned on
      When a turn in "Demo" ends completed with "Our launch date is secret."
      Then "After turn" has run once with the text "They said: Our launch date is secret."
      And that run of "After turn" stored nothing of "Our launch date is secret."

    Scenario: A turn trigger skips turns started by flows by default
      Given a project "Demo"
      And the flow "After turn" with a turn trigger in "Demo" and a state writer
      And "After turn" is turned on
      When a flow-started turn in "Demo" ends completed with "Automated reply."
      Then "After turn" has not run

    Scenario: A page trigger starts its flow when a Space page changes
      Given the Space "Notes" with the page "Log"
      And the flow "On edit" with a page trigger on "Log" and a state writer
      And "On edit" is turned on
      When the user adds "Shipped today." to the page "Log"
      Then "On edit" has run once with the text "Shipped today."

    Scenario: A page trigger that writes back to the same page does not trigger itself
      Given the Space "Notes" with the page "Log"
      And the flow "Echo" with a page trigger on "Log" that writes back to "Log"
      And "Echo" is turned on
      When the user adds "Hello" to the page "Log"
      Then "Echo" has run once
      And the page "Log" now says "Acknowledged"

  @mc
  Rule: What the core's nodes do

    Scenario: A template leaves a name it does not know as written
      Given the flow "Greeter" with a manual trigger, a template "Hello {{name}} from {{place}}" and a state writer
      When the user runs "Greeter" now with the name "Ada"
      Then the template's preview is "Hello Ada from {{place}}"

    Scenario: A flow remembers a value between runs
      Given the flow "Counter" that reads its state "count" and writes it back
      When the user runs "Counter" now twice
      Then the second run read what the first run wrote

    Scenario: An agent node starts a thread, waits for its turn and passes on its answer
      Given a project "Demo"
      And the flow "Ask agent" with a manual trigger, a template "say Hi!" and an agent run in "Demo"
      When the user runs "Ask agent" now
      Then the agent node's text is "Hi!" and it names the thread it started
      And the run ends completed

    Scenario: Cancelling a run stops the turn its agent node started
      Given a project "Demo"
      And the flow "Ask agent" with a manual trigger, a template "wait for me" and an agent run in "Demo"
      And the user starts "Ask agent"
      And the agent node is waiting on its turn
      When the user cancels that run
      Then the run ends cancelled
      And the agent's thread has no turn going

    Scenario: Cancelling a run stops every turn its for each's agents started
      Given a project "Demo"
      And the flow "Ask agents" running an agent in "Demo" for each of the prompts it is given
      And the user starts "Ask agents" with the prompts "wait for me" and "wait for me"
      And both of its agents are waiting on their turns
      When the user cancels that run
      Then the run ends cancelled
      And no thread its agents started has a turn going

    Scenario: A flow posts to Slack
      Given Slack is connected
      And the flow "Announce" with a manual trigger, a template "Shipped" and a Slack post to "#planning"
      When the user runs "Announce" now
      Then Slack was sent "Shipped" in "#planning"

    Scenario: A flow writes a page
      Given the Space "Notes" with the page "Log"
      And the flow "Logger" with a manual trigger, a template "Ran today" and a page writer to "Log"
      When the user runs "Logger" now
      Then the page "Log" says "Ran today"

    Scenario: A flow makes an image
      Given the Space "Art"
      And image generation is available
      And the flow "Painter" with a manual trigger, a template "A red fox" and an image generator in "Art"
      When the user runs "Painter" now
      Then "Art" has a generated image of "A red fox"
      And the image node's output names that image

    Scenario: A flow publishes a value clients watch
      Given the flow "Reporter" with a manual trigger, a template "All good" and a publish to "status"
      And a client watching the topic "status" of the flow "Reporter"
      When the user runs "Reporter" now
      Then the watching client sees "All good"

    Scenario: A plugin's flow publishes as the plugin, so the plugin's pages hear it
      Given the running plugin "costs" owns the flow "Costs" with a manual trigger, a template "12 USD" and a publish to "total"
      And a client watching the topic "total" of the plugin "costs"
      When the user runs "Costs" now
      Then the watching client sees "12 USD"
