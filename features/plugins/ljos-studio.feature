# Sources:
#   plugins/ljos-studio/plugin.json (permissions, settings, the Studio page)
#   plugins/ljos-studio/mc/ljos_studio.ex (Studio's server for agents; the page's status, overview, pins, deck export and open)
#   plugins/ljos-studio/mc/design.ex (DESIGN.md tokens and the export manifests, read from the project's folder)
#   plugins/ljos-studio/mc/client.ex (a short MCP session with studio --mcp for the page)
#   plugins/ljos-studio/ui/StudioPage.qml (the page)
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (an extension's mcp_servers/1)
#   apps/server-ex/lib/hal_c2/mcp/connectors.ex (plugin servers join the thread's connectors)
#   apps/server-ex/lib/hal_c2/plugins/host.ex (workspaces/1 for plugins)
#   apps/server-ex/priv/bundled-plugins.txt (ljos-studio ships with every MC)
#   hal-c2/hal-c2#1942 (Studio's MCP tools for every provider's agents)
#   docs/user/ljos-studio.md
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/ljos-studio.feature
# (steps in test/steps/plugins/ljos_studio_steps.exs) against a fake studio
# (test/support/fake_studio.py), as CI has no Ljós Studio. The page is covered by
# plugins/ljos-studio/test/tst_StudioPage.qml against a fake MC part; desktop
# tst_Features steps are the follow-up that takes the @backlog-desktop tags off,
# and the phone's runner takes the same steps for the @backlog-mobile ones. The terminal client has
# no plugin pages, and a canvas tool does not belong in a terminal, so there is no
# @tui page; agents in every client get Studio's tools all the same, from the MC.

@plugin-ljos-studio
Feature: Ljós Studio
  The Ljós Studio plugin brings Ljós Studio, the design tool for Ljós apps, into
  HAL-C2. With Studio installed on the MC's machine, the agent of every thread
  gets Studio's MCP server, started in the thread's checkout, whatever its
  provider, as long as the provider takes MCP servers on stdio. The Studio page
  shows a project's DESIGN.md tokens, its comment pins and its recent exports,
  hands the open pins to an agent, exports a deck and opens the project in
  Studio's window on the MC's machine. Without Studio the plugin gives agents
  nothing and says how to install it.

  @mc
  Scenario: The plugin ships with the MC and stays off until turned on
    Given an MC with a plugins directory
    And the MC ships the bundled Ljós Studio plugin
    When the MC starts
    Then "ljos-studio" is listed as bundled
    And "ljos-studio" stays disabled

  Rule: Agents of every provider get Studio's tools where they work

    Background:
      Given an MC running the Ljós Studio plugin with Studio installed
      And a Studio project "site"

    @mc
    Scenario: Codex and Claude agents get Studio's server in the project's folder
      Given a Codex thread "Tokens" and a Claude thread "Pins" in the Studio project "site"
      Then the agent of "Tokens" gets Studio's server in the folder of "site"
      And the agent of "Pins" gets Studio's server in the folder of "site"
      And Studio's server lets agents edit, write files and run previews

    @mc
    Scenario: An agent in a worktree gets Studio's server in its worktree
      Given a Codex thread "Branch" in the Studio project "site" working in a worktree of it
      Then the agent of "Branch" gets Studio's server in that worktree

    @mc
    Scenario: The plugin's settings narrow what agents may do with Studio
      Given the Ljós Studio plugin lets agents "inspect" only
      And a Codex thread "Tokens" and a Claude thread "Pins" in the Studio project "site"
      Then Studio's server lets the agent of "Tokens" only look

    @mc
    Scenario: A project turns Studio's server off as it does a connector
      Given the Studio project "site" turned off the MCP connector "plugin:ljos-studio:ljos-studio"
      And a Codex thread "Tokens" and a Claude thread "Pins" in the Studio project "site"
      Then the agent of "Tokens" gets no Studio server

    @mc
    Scenario: Without Studio agents get nothing, and the page says how to install it
      Given Studio is not installed on the MC's machine
      And a Codex thread "Tokens" and a Claude thread "Pins" in the Studio project "site"
      Then the agent of "Tokens" gets no Studio server
      And the Studio page says Studio is not installed, with how to install it

  Rule: The Studio page shows a project's design, pins and exports

    Background:
      Given an MC running the Ljós Studio plugin with Studio installed
      And a Studio project "site"
      And "site" has a DESIGN.md with the colour "Colors.primary" "#4f46e5" and the spacing "Spacing.md" "16"
      And "site" has an open pin "c1" on "Main.qml" line 12 saying "Make the title larger"
      And "site" has a resolved pin "c2" on "Main.qml" line 30 saying "Darker footer"

    @mc
    Scenario: The page shows the project's tokens, its pins and its documents
      When the Studio page opens "site"
      Then it shows the token "Colors.primary" with the value "#4f46e5" under "Colors"
      And it shows the token "Spacing.md" with the value "16" under "Spacing"
      And it shows the pin "c1" open on "Main.qml" line 12
      And it shows the pin "c2" resolved
      And it counts 1 open pin
      And it lists the document "Main.qml"

    @mc
    Scenario: Handing the pins to an agent starts a thread on the open ones
      When the Studio page hands the pins of "site" to an agent
      Then a thread "Studio pins in site" starts in "site"
      And its first message names the pin "c1" and "Make the title larger"
      And its first message does not name the pin "c2"

    @mc
    Scenario: A deck exported from the page is listed with the exports
      When the Studio page exports "Main.qml" of "site" as a "pdf" deck
      Then the deck is written to "build/pdf/deck.pdf" in "site", on the MC's machine
      And the Studio page lists a "pdf" export of "Main.qml" with 2 slides

    @mc
    Scenario: Studio opens only where the MC's machine has a display
      Given the MC's machine has no display
      When the Studio page opens "site" in Studio
      Then the page is told the MC's machine has no display to open Studio on

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The page shows a project's tokens with their colours
      Given the Studio page shows "site"
      Then each colour token shows a swatch of its colour beside its name and value

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The page says where Studio opens
      Given the Studio page shows "site" from a client on another machine
      Then the open button names the MC's machine Studio opens on

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: Without Studio the page shows how to install it
      Given Studio is not installed on the MC's machine
      When the Studio page shows "site"
      Then it shows how to install Studio instead of the pins and the actions
