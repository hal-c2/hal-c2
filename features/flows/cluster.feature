# Sources:
#   hal-c2/hal-c2#3123 (the Flows page showed only the paired MC's flows)
#   apps/server-ex/lib/hal_c2/web/socket.ex (a stream followed by environment, keyed by
#     its MC; an RPC named by environment runs on the MC that serves it)
#   apps/server-ex/lib/hal_c2/flows.ex, apps/server-ex/lib/hal_c2/flows/rpc.ex
#   apps/desktop/shell/src/controllers/flows/ (the Flows page over every member)
#   apps/tui/src/host/sections/flows.ts (the TUI's Flows section over every member)
#   hal-c2/hal-c2#3133 (the TUI's part)
#   features/connections/cluster.feature (the sidebar the Flows page lists like)

Feature: Flows across a cluster
  Every MC keeps its own flows in its own event log; nothing copies them to another
  member. A client paired with one member shows the flows of every member it can
  reach, each named by the machine it lives on, and sends what the user does with a
  flow to the MC that owns it. A member that goes offline keeps its flows listed,
  unavailable, until it comes back.

  @mc
  Rule: The connected MC carries every member's flows

    Scenario: A client follows every member's flows over one socket
      Given a client connected to the first member
      And the flow "Here" on the first member
      And the flow "There" on the second member
      When it follows the flows of both members by their environments
      Then the first member's flows hold "Here" and not "There"
      And the second member's flows hold "There" and not "Here"

    Scenario: A flow is changed on the member that owns it
      Given a client connected to the first member
      And the flow "There" on the second member
      When it renames the flow "There" to "Garden" by the second member's environment
      Then the second member has the flow "Garden"
      And the first member has no flow "Garden"

    Scenario: A flow is created on the member the client names
      Given a client connected to the first member
      When it creates the flow "Made there" by the second member's environment
      Then the second member has the flow "Made there"
      And the first member has no flow "Made there"

    Scenario: A run on another member shows on its flow
      Given a client connected to the first member
      And the flow "There" on the second member, started by hand
      When it follows the flow "There" by the second member's environment
      And it runs the flow "There" by the second member's environment
      Then the run shows on the flow it follows

    Scenario: A member going offline leaves its flows to come back
      Given a client connected to the first member
      And the flow "Here" on the first member
      And the flow "There" on the second member
      And it follows the flows of both members by their environments
      When the other machine goes to sleep
      Then the client is told the second member's flows are unavailable
      And the first member's flows still stream
      When that member reconnects
      And it follows the second member's flows again
      Then the second member's flows hold "There" and not "Here"

  @desktop @mobile @backlog-mobile
  Rule: The Flows page lists every member's flows

    Scenario: The Flows page lists every member's flows, each naming its machine
      Given the machine "studio" is in this machine's cluster
      And the flow "Here" on this machine
      And the flow "There" on "studio"
      When the user opens the Flows page
      Then the flow "Here" is listed on this machine
      And the flow "There" is listed on "studio"

    Scenario: What the user does with a flow goes to the machine that owns it
      Given the machine "studio" is in this machine's cluster
      And the flow "There" on "studio"
      When the user opens the flow "There"
      And the user renames the flow "There" to "Garden"
      Then the machine "studio" was asked to rename the flow
      And this machine was not asked to rename it

    Scenario: A new flow is made on the machine the user picks
      Given the machine "studio" is in this machine's cluster
      When the user creates a flow "Made there" on "studio"
      Then the flow "Made there" is listed on "studio"

    Scenario: An offline machine's flows stay listed, unavailable, until it is back
      Given the machine "studio" is in this machine's cluster
      And the flow "There" on "studio"
      When the user opens the Flows page
      And the machine "studio" goes offline
      Then the flow "There" is listed on "studio" as unavailable
      When the machine "studio" comes back
      Then the flow "There" is listed on "studio" as available

  # apps/tui/src/host/sections/flows.ts; steps in apps/tui/features/support/steps/flows.steps.ts.
  @tui
  Rule: The TUI's Flows section lists every member's flows

    Scenario: The TUI lists every member's flows and acts on each where it lives
      Given the machine "studio" is in this machine's cluster
      And the flow "There" on "studio"
      When the user opens the Flows section
      Then the flow "There" is listed on "studio"
      When the user renames the flow "There" to "Garden"
      Then the machine "studio" was asked to rename the flow
      And this machine was not asked to rename it

    Scenario: The TUI makes a new flow on the machine the user picks
      Given the machine "studio" is in this machine's cluster
      When the user opens the Flows section
      And the user creates a flow "Made there" on "studio"
      Then the flow "Made there" is listed on "studio"

    Scenario: The TUI keeps an offline machine's flows listed, unavailable, until it is back
      Given the machine "studio" is in this machine's cluster
      And the flow "There" on "studio"
      When the user opens the Flows section
      And the machine "studio" goes offline
      Then the flow "There" is listed on "studio" as unavailable
      When the machine "studio" comes back
      Then the flow "There" is listed on "studio" as available
