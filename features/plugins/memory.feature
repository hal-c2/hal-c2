# Sources:
#   plugins/memory/plugin.json (permissions, the page)
#   plugins/memory/mc/memory.ex (agent tools, scopes, following turns, proposals, keeping memory, the memory topic)
#   plugins/memory/mc/graph.ex (entities, relations, observations and their provenance; proposals; search, open, read)
#   plugins/memory/mc/guard.ex (secrets redacted, tools that bring outside content in, project keys)
#   plugins/memory/mc/nodes.ex (memory.extract, memory.save, memory.search, memory.read flow nodes)
#   plugins/memory/flows/memory.json (shipped turn-to-memory flow, off by default)
#   apps/server-ex/lib/hal_c2/flows/nodes/triggers.ex (trigger.turn's includeText)
#   apps/server-ex/lib/hal_c2/flows/run.ex (ctx.approved?: a person approved the proposal)
#   plugins/memory/ui/MemoryPage.qml (scopes, provenance, the review queue, edit and delete)
#   apps/server-ex/lib/hal_c2/plugins/host.ex (await_feed/2, thread_project/2, lineage/2, history/3, turn_answer/3, projects/1 for plugins)
#   apps/server-ex/lib/hal_c2/orchestration/handoff.ex (what a run's conversation is handed: the thread's own transcript, a fork merged back)
#   apps/server-ex/lib/hal_c2/plugins/feed.ex (turn events reach a plugin in order, one at a time)
#   docs/user/memory.md
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/memory.feature
# (steps in test/steps/plugins/memory_steps.exs); what the agents call is fed to the
# plugin as the MC's turn feed would. The page is covered by
# plugins/memory/test/tst_MemoryPage.qml against a fake MC part; desktop tst_Features
# steps are the follow-up that takes the @backlog-desktop tags off, and the phone's
# runner takes the same steps for the @backlog-mobile ones.

@plugin-memory
Feature: Memory
  The memory plugin is memory every agent shares, whatever its provider: entities
  (people, services, conventions, decisions), the relations between them and
  observations about them. Agents search, read and change it through the plugin's
  tools in HAL-C2's MCP server. Memory is the user's, read in every project, or a
  project's, shared by every clone and worktree of its repository. Each observation
  keeps the thread, provider and model that wrote it, when, and how far to trust it.
  A conversation that took in outside content may still read memory, but what it
  writes waits for the user to approve it on the Memory page.

  Background:
    Given an MC running the memory plugin
    And a project "api" whose remote is "git@github.com:acme/api.git"

  Rule: Agents of every provider share one memory through the plugin's tools

    @mc
    Scenario: What one agent remembers, an agent of another provider finds
      Given a Codex thread "Auth" and a Claude thread "Billing" in "api"
      When the agent in "Auth" remembers that "auth-service" "Issues JWTs that last 15 minutes"
      And the agent in "Billing" searches memory for "jwt"
      Then it finds "auth-service" holding "Issues JWTs that last 15 minutes"
      And that was written by the agent of "Auth" on "codex", trusted as "agent"

    @mc
    Scenario: Agents get a small set of memory tools
      Given a Codex thread "Auth" in "api"
      Then the agent in "Auth" has the memory tools search, open, read, create, add observations and delete

    @mc
    Scenario: Every clone of a repository shares its memory, and a project without a remote keeps its own
      Given a project "api-clone" whose remote is "https://github.com/Acme/API.git"
      And a project "scratch" without a remote
      And Codex threads "Auth" in "api", "Clone" in "api-clone" and "Notes" in "scratch"
      When the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent in "Clone" finds "auth-service" in memory
      And the agent in "Notes" does not find "auth-service" in memory

    @mc
    Scenario: What holds for the user is read in every project
      Given a project "scratch" without a remote
      And Codex threads "Auth" in "api" and "Notes" in "scratch"
      When the agent in "Auth" remembers for the user that "style" "Prefers small pull requests"
      Then the agent in "Notes" finds "style" in memory

    @mc
    Scenario: An agent deletes what became wrong
      Given a Codex thread "Auth" in "api"
      And the agent in "Auth" remembered that "auth-service" "Issues JWTs"
      When the agent in "Auth" deletes "auth-service" from memory
      Then the agent in "Auth" does not find "auth-service" in memory

    @mc
    Scenario: A fact about an entity memory does not have is refused
      Given a Codex thread "Auth" in "api"
      When the agent in "Auth" adds "Issues JWTs" to "auth-service"
      Then memory tells the agent "No entity auth-service in this memory; create it first."

  Rule: A conversation that took in outside content proposes what it writes

    @mc
    Scenario Outline: A thread that called <tool> still reads memory, but its writes wait for the user
      Given a Codex thread "Auth" in "api"
      And the agent in "Auth" remembered that "auth-service" "Issues JWTs"
      When the agent in "Auth" calls <tool>
      And the agent in "Auth" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user
      And the agent in "Auth" finds "auth-service" in memory without "Tokens last a day"
      And the Memory page has a proposal from "Auth" to remember "Tokens last a day"

      Examples:
        | tool                            |
        | "WebFetch"                      |
        | "web_search"                    |
        | "github.get_issue"              |
        | "mcp__hal-c2__preview_navigate" |

    @mc
    Scenario: A provider's own web search, which names no tool, brings outside content in
      Given a Codex thread "Auth" in "api"
      When the agent in "Auth" searches the web with its provider's own search
      And the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent is told its change waits for the user because it called "web_search"

    @mc
    Scenario: A conversation the plugin joins late is judged by its provider's own web searches too
      Given a Codex thread "Auth" in "api" whose earlier turn searched the web with its provider's own search while the memory plugin was off
      When the agent in "Auth" continues its conversation
      And the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent is told its change waits for the user because it called "web_search"

    @mc
    Scenario: HAL-C2's own tools and the agent's own work bring nothing in from outside
      Given a Codex thread "Auth" in "api"
      When the agent in "Auth" calls "Bash"
      And the agent in "Auth" calls "hal-c2.delegate_task"
      And the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent in "Auth" finds "auth-service" in memory

    @mc
    Scenario: The user approves a proposal, which keeps who proposed it
      Given a Codex thread "Auth" in "api" whose agent called "WebFetch"
      And the agent in "Auth" remembers that "auth-service" "Tokens last a day"
      When the user approves the proposal on the Memory page
      Then the agent in "Auth" finds "auth-service" holding "Tokens last a day"
      And that was written by the agent of "Auth" on "codex", trusted as "human-approved"
      And the Memory page has no proposals

    @mc
    Scenario: The user rejects a proposal, and memory stays as it was
      Given a Codex thread "Auth" in "api" whose agent called "WebFetch"
      And the agent in "Auth" remembers that "auth-service" "Tokens last a day"
      When the user rejects the proposal on the Memory page
      Then the Memory page has no proposals
      And the agent in "Auth" does not find "auth-service" in memory

    @mc
    Scenario: A new conversation in the thread writes straight to memory again
      Given a Codex thread "Auth" in "api" whose agent called "WebFetch"
      When the agent in "Auth" starts a new conversation
      And the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent in "Auth" finds "auth-service" in memory

    @mc
    Scenario: A thread whose turn the plugin did not follow from its start proposes
      Given a Codex thread "Auth" in "api" whose turn started before the memory plugin heard of it
      When the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent is told its change waits for the user

    @mc
    Scenario: A conversation the plugin joins late is judged by the turns it ran before
      Given a Codex thread "Auth" in "api" whose earlier turn called "WebFetch" while the memory plugin was off
      When the agent in "Auth" continues its conversation
      And the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent is told its change waits for the user because it called "WebFetch"

    @mc
    Scenario: A conversation the plugin joins late is judged by every turn it ran, not only the latest
      Given a Codex thread "Auth" in "api" that ran 60 turns while the memory plugin was off, the first calling "WebFetch"
      When the agent in "Auth" continues its conversation
      And the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent is told its change waits for the user because it called "WebFetch"

    @mc
    Scenario: A conversation that ran more turns than the plugin reads back proposes
      Given a Codex thread "Auth" in "api" that ran 501 turns while the memory plugin was off, none taking in outside content
      When the agent in "Auth" continues its conversation
      And the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent is told its change waits for the user because it ran more turns than the memory plugin reads back

    @mc
    Scenario: A thread delegated by a conversation that took in outside content proposes what it writes
      Given a Codex thread "Lead" in "api" whose agent called "WebFetch"
      And the agent in "Lead" delegated a Codex thread "Helper"
      When the agent in "Lead" starts a new conversation
      And the agent in "Helper" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the thread that delegated it took in outside content

    @mc
    Scenario: A delegated thread still running proposes once the thread that delegated it takes in outside content
      Given a Codex thread "Lead" in "api"
      And the agent in "Lead" delegated a Codex thread "Helper"
      When the agent in "Lead" calls "WebFetch"
      And the agent in "Helper" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the thread that delegated it took in outside content

    @mc
    Scenario: After a restart, a delegated thread proposes until the thread that delegated it is judged again
      Given a Codex thread "Lead" in "api" whose earlier turn called "WebFetch" while the memory plugin was off
      And the agent in "Lead" continues its conversation
      And the agent in "Lead" delegated a Codex thread "Helper"
      When the memory plugin restarts
      And the agent in "Helper" continues its conversation
      And the agent in "Helper" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user
      When the agent in "Lead" continues its conversation
      And the agent in "Helper" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the thread that delegated it took in outside content


    @mc
    Scenario: A delegated thread keeps what reached it through a new conversation of its own
      Given a Codex thread "Lead" in "api" whose agent called "WebFetch"
      And the agent in "Lead" delegated a Codex thread "Helper"
      When the agent in "Lead" starts a new conversation
      And the agent in "Helper" starts a new conversation
      And the agent in "Helper" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the thread that delegated it took in outside content

    @mc
    Scenario: After a restart, a new conversation of the thread that delegated it judges the one before for a delegated thread
      Given a Codex thread "Lead" in "api" whose earlier turn called "WebFetch" while the memory plugin was off
      And the agent in "Lead" continues its conversation
      And the agent in "Lead" delegated a Codex thread "Helper"
      When the memory plugin restarts
      And the agent in "Helper" continues its conversation
      And the agent in "Lead" starts a new conversation
      And the agent in "Helper" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the thread that delegated it took in outside content
      When the agent in "Lead" remembers that "auth-service" "Issues JWTs"
      Then the agent in "Lead" finds "auth-service" in memory

    @mc
    Scenario: A fork of a conversation that took in outside content proposes from its first turn
      Given a Codex thread "Lead" in "api" whose earlier turn called "WebFetch" while the memory plugin was off
      And the user forks "Lead" into "Spin-off"
      When the agent in "Spin-off" answers a message
      And the agent in "Spin-off" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because it called "WebFetch"

    @mc
    Scenario: A fork taken from before the outside content came in writes straight to memory
      Given a Codex thread "Lead" in "api" that ran a turn, then one calling "WebFetch", while the memory plugin was off
      And the user forks "Lead" into "Spin-off" from its first turn
      When the agent in "Spin-off" answers a message
      And the agent in "Spin-off" remembers that "auth-service" "Issues JWTs"
      Then the agent in "Spin-off" finds "auth-service" in memory

    @mc
    Scenario: A fork of a thread tainted by the thread that delegated it proposes
      Given a Codex thread "Lead" in "api" whose agent called "WebFetch"
      And the agent in "Lead" delegated a Codex thread "Helper"
      And the first turn in "Helper" ends
      And the user forks "Helper" into "Spin-off"
      When the agent in "Spin-off" answers a message
      And the agent in "Spin-off" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the conversation it was forked from took in outside content

    @mc
    Scenario: A fork of a fork proposes for what the thread that delegated the first source took in
      Given a Codex thread "Lead" in "api" whose agent called "WebFetch"
      And the agent in "Lead" delegated a Codex thread "Helper"
      And the first turn in "Helper" ends
      And the user forks "Helper" into "Spin-off"
      And the agent in "Spin-off" answers a message
      And the user forks "Spin-off" into "Second spin-off"
      When the agent in "Second spin-off" answers a message
      And the agent in "Second spin-off" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the conversation it was forked from took in outside content

    @mc
    Scenario: After a restart, a fork is judged as it was before
      Given a Codex thread "Lead" in "api" whose earlier turn called "WebFetch" while the memory plugin was off
      And the agent in "Lead" continues its conversation
      And the agent in "Lead" delegated a Codex thread "Helper"
      And the first turn in "Helper" ends
      And the user forks "Helper" into "Spin-off"
      And the agent in "Spin-off" answers a message
      When the memory plugin restarts
      And the agent in "Spin-off" continues its conversation
      And the agent in "Spin-off" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the conversation it was forked from took in outside content

    @mc
    Scenario: A fork whose source is gone when it first runs proposes
      Given a Codex thread "Lead" in "api"
      And the first turn in "Lead" ends
      And the user forks "Lead" into "Spin-off"
      And the user deletes the thread "Lead"
      When the agent in "Spin-off" answers a message
      And the agent in "Spin-off" remembers that "auth-service" "Issues JWTs"
      Then the agent is told its change waits for the user because the conversation it was forked from is no longer here

    @mc
    Scenario: A thread delegated by a fork proposes with it
      Given a Codex thread "Lead" in "api" whose earlier turn called "WebFetch" while the memory plugin was off
      And the user forks "Lead" into "Spin-off"
      When the agent in "Spin-off" answers a message
      And the agent in "Spin-off" delegated a Codex thread "Helper"
      And the agent in "Helper" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the thread that delegated it took in outside content

    @mc
    Scenario: A new conversation of a fork writes straight to memory again
      Given a Codex thread "Lead" in "api" whose agent called "WebFetch"
      And the agent in "Lead" delegated a Codex thread "Helper"
      And the first turn in "Helper" ends
      And the user forks "Helper" into "Spin-off"
      And the agent in "Spin-off" answers a message
      When the agent in "Spin-off" starts a new conversation
      And the agent in "Spin-off" remembers that "auth-service" "Issues JWTs"
      Then the agent in "Spin-off" finds "auth-service" in memory

    @mc
    Scenario: A thread that moves to another provider goes on proposing, as it is handed the conversation
      Given a Codex thread "Auth" in "api"
      And the agent in "Auth" answers a message
      And the agent in "Auth" calls "WebFetch"
      When the agent in "Auth" answers a message on Claude
      And the agent in "Auth" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because it called "WebFetch"

    @mc
    Scenario: A thread that ran nothing outside writes straight to memory after moving to another provider
      Given a Codex thread "Auth" in "api"
      And the agent in "Auth" answers a message
      When the agent in "Auth" answers a message on Claude
      And the agent in "Auth" remembers that "auth-service" "Issues JWTs"
      Then the agent in "Auth" finds "auth-service" in memory

    @mc
    Scenario: A thread proposes from the turn that takes a fork merged back, if the fork took in outside content
      Given a Codex thread "Lead" in "api"
      And the agent in "Lead" answers a message
      And the user forks "Lead" into "Spin-off"
      And a turn in "Spin-off" called "WebFetch" while the memory plugin was off
      When the fork "Spin-off" is merged back into "Lead"
      And the agent in "Lead" remembers that "billing" "Bills monthly"
      Then the agent in "Lead" finds "billing" in memory
      When the agent in "Lead" answers a message
      And the agent in "Lead" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because a fork merged back into it took in outside content

    @mc
    Scenario: After a restart, a thread goes on proposing for a fork merged back that took in outside content
      Given a Codex thread "Lead" in "api"
      And the agent in "Lead" answers a message
      And the user forks "Lead" into "Spin-off"
      And a turn in "Spin-off" called "WebFetch" while the memory plugin was off
      And the fork "Spin-off" is merged back into "Lead"
      And the agent in "Lead" answers a message
      When the memory plugin restarts
      And the agent in "Lead" continues its conversation
      And the agent in "Lead" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because a fork merged back into it took in outside content

    @mc
    Scenario: After a restart, a thread goes on proposing for a fork merged back that was rewound past the outside content since
      Given a Codex thread "Lead" in "api"
      And the agent in "Lead" answers a message
      And the user forks "Lead" into "Spin-off"
      And a turn in "Spin-off" called "WebFetch" while the memory plugin was off
      And the fork "Spin-off" is merged back into "Lead"
      And the agent in "Lead" answers a message
      And "Spin-off" is rewound past its last turn
      When the memory plugin restarts
      And the agent in "Lead" continues its conversation
      And the agent in "Lead" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because a fork merged back into it took in outside content

    @mc
    Scenario: A fork merged back that took in nothing from outside changes nothing
      Given a Codex thread "Lead" in "api"
      And the agent in "Lead" answers a message
      And the user forks "Lead" into "Spin-off"
      And the agent in "Spin-off" answers a message
      When the fork "Spin-off" is merged back into "Lead"
      And the agent in "Lead" answers a message
      And the agent in "Lead" remembers that "auth-service" "Issues JWTs"
      Then the agent in "Lead" finds "auth-service" in memory

    @mc
    Scenario: A thread proposes once it takes a fork merged back that is gone since
      Given a Codex thread "Lead" in "api"
      And the agent in "Lead" answers a message
      And the user forks "Lead" into "Spin-off"
      And the agent in "Spin-off" answers a message
      And the fork "Spin-off" is merged back into "Lead"
      And the user deletes the thread "Spin-off"
      When the agent in "Lead" answers a message
      And the agent in "Lead" remembers that "auth-service" "Issues JWTs"
      Then the agent is told its change waits for the user because the plugin cannot judge a fork merged back into it

    @mc
    Scenario: A delegated thread proposes though its first turn starts after a new conversation of the thread that delegated it
      Given a Codex thread "Lead" in "api" whose agent called "WebFetch"
      And the agent in "Lead" delegated a Codex thread "Helper" whose turn has not started
      When the agent in "Lead" starts a new conversation
      And the agent in "Helper" starts a new conversation
      And the agent in "Helper" remembers that "auth-service" "Tokens last a day"
      Then the agent is told its change waits for the user because the thread that delegated it took in outside content

  Rule: Memory never keeps a secret

    @mc
    Scenario: A token in what an agent remembers is redacted, and the agent is told
      Given a Codex thread "Auth" in "api"
      When the agent in "Auth" remembers that "deploy" "Deploy with ghp_abcdefghijklmnopqrstuvwxyz0123"
      Then the agent is told a secret was redacted
      And the agent in "Auth" finds "deploy" holding "Deploy with [redacted]"

    @mc
    Scenario: A quoted secret is redacted whole
      Given a Codex thread "Auth" in "api"
      When the agent in "Auth" remembers that "db" "Connect with password: 'correct horse battery'"
      Then the agent is told a secret was redacted
      And the agent in "Auth" finds "db" holding "Connect with password: '[redacted]'"

    @mc
    Scenario: A secret in a thread's title is not kept with what the thread wrote
      Given a Codex thread "Rotate token: abcdef123456" in "api"
      When the agent in "Rotate token: abcdef123456" remembers that "auth-service" "Issues JWTs"
      Then the agent in "Rotate token: abcdef123456" finds "auth-service" holding "Issues JWTs"
      And that was written in a thread titled "Rotate token: [redacted]"

  Rule: The user owns memory: every way in has a way out

    @mc
    Scenario: The user edits a fact, which becomes theirs
      Given a Codex thread "Auth" in "api"
      And the agent in "Auth" remembered that "auth-service" "Issues JWTs"
      When the user changes that fact to "Issues JWTs signed with RS256" on the Memory page
      Then the agent in "Auth" finds "auth-service" holding "Issues JWTs signed with RS256"
      And that was written by the agent of "Auth" on "codex", trusted as "human-approved"

    @mc
    Scenario: The user deletes a fact
      Given a Codex thread "Auth" in "api"
      And the agent in "Auth" remembered that "auth-service" "Issues JWTs"
      When the user deletes the fact "Issues JWTs" on the Memory page
      Then the agent in "Auth" finds "auth-service" in memory without "Issues JWTs"

    @mc
    Scenario: The user forgets a project's memory
      Given a Codex thread "Auth" in "api"
      And the agent in "Auth" remembered that "billing" "Bills monthly"
      When the user forgets the memory of "acme/api" on the Memory page
      Then the agent in "Auth" does not find "billing" in memory
      And the Memory page lists only the user's memory

    @mc
    Scenario: Forgetting a project's memory drops the proposals waiting for it
      Given a Codex thread "Auth" in "api"
      And the agent in "Auth" remembered that "billing" "Bills monthly"
      And the agent in "Auth" calls "WebFetch"
      And the agent in "Auth" remembers that "billing" "Bills yearly"
      When the user forgets the memory of "acme/api" on the Memory page
      Then the Memory page has no proposals

    @mc
    Scenario: Memory outlives a restart of the plugin
      Given a Codex thread "Auth" in "api"
      And the agent in "Auth" remembered that "auth-service" "Issues JWTs"
      When the memory plugin restarts
      Then the agent in "Auth" finds "auth-service" in memory

    @mc
    Scenario: Memory that cannot be read is held until the user starts afresh
      Given a Codex thread "Auth" in "api"
      And the memory plugin's file holds something that is not memory
      When the memory plugin restarts
      Then the agent in "Auth" is told memory is held when it searches memory
      And the Memory page says memory is held
      When the user starts afresh on the Memory page
      Then the unreadable file is kept beside the new memory
      And the agent in "Auth" searches memory and finds it empty

  Rule: The Memory page shows memory by scope, and the user reviews and changes it

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The page lists memory by scope with where each fact came from
      Given the agent of "Auth" on codex remembered that "auth-service" "Issues JWTs" in "acme/api"
      When the user opens the Memory page
      Then it lists the user's memory and the memory of "acme/api"
      And opening "acme/api" shows "auth-service" with "Issues JWTs", by "Auth" on codex, trusted as agent

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The page's review queue shows why each proposal waits
      Given the agent of "Auth" proposed remembering "Tokens last a day" after calling "WebFetch"
      When the user opens the Memory page
      Then the review queue shows the proposal, why it waits and which thread made it

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The user approves a proposal on the page
      Given the agent of "Auth" proposed remembering "Tokens last a day" after calling "WebFetch"
      When the user approves the proposal on the Memory page
      Then "Tokens last a day" is in the memory of "acme/api", trusted as human-approved

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The user rejects a proposal on the page
      Given the agent of "Auth" proposed remembering "Tokens last a day" after calling "WebFetch"
      When the user rejects the proposal on the Memory page
      Then the review queue is empty and memory does not hold "Tokens last a day"

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The user changes a fact on the page
      Given the memory of "acme/api" holds "auth-service" with "Issues JWTs"
      When the user changes "Issues JWTs" to "Issues JWTs signed with RS256" on the Memory page
      Then the page shows "auth-service" with "Issues JWTs signed with RS256", trusted as human-approved

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The user deletes a fact on the page
      Given the memory of "acme/api" holds "auth-service" with "Issues JWTs"
      When the user deletes "Issues JWTs" on the Memory page
      Then the page shows "auth-service" without "Issues JWTs"

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The user adds a fact on the page
      Given the memory of "acme/api" holds "auth-service" with "Issues JWTs"
      When the user adds "Signs with RS256" to "auth-service" on the Memory page
      Then the page shows "auth-service" with "Signs with RS256", trusted as human-approved

    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The user forgets a scope on the page
      Given the memory of "acme/api" holds "auth-service" with "Issues JWTs"
      When the user forgets the memory of "acme/api" on the Memory page
      Then the page lists only the user's memory

  Rule: The plugin ships a turn-to-memory flow that asks before remembering

    @mc
    Scenario: The shipped turn-to-memory flow is installed turned off
      When flows start for the memory plugin
      Then the memory plugin's turn-to-memory flow is installed and turned off

    @mc
    Scenario: The memory plugin registers its flow node types
      When flows start for the memory plugin
      Then the flow node catalog includes "memory.extract", "memory.save", "memory.search" and "memory.read"

    @mc
    Scenario: Every input of the memory node types says whether it is optional
      When flows start for the memory plugin
      Then every input of the memory node types says whether it is optional

    @mc
    Scenario: A memory save with nothing connected to its candidate fails saying so
      Given flows start for the memory plugin
      When the user runs a flow whose "memory.save" node has nothing connected
      Then the run of that flow fails with "Nothing is connected to Candidate."

    @mc
    Scenario: Approving the shipped flow's proposal saves extracted memories with provenance
      Given the memory plugin's turn-to-memory flow is on
      And a Codex thread "Auth" in "api"
      When the turn in "Auth" finishes with "Remember: auth-service (service): Issues JWTs that last 15 minutes"
      Then the turn-to-memory flow pauses on a proposal mentioning "Issues JWTs that last 15 minutes"
      And the agent in "Auth" does not find "auth-service" in memory
      When the user approves the turn-to-memory flow's proposal
      Then the turn-to-memory flow run completes
      And the agent in "Auth" finds "auth-service" holding "Issues JWTs that last 15 minutes"
      And that was written by the agent of "Auth" on "codex", trusted as "human-approved"

    @mc
    Scenario: The shipped flow's run keeps none of the turn's text
      Given the memory plugin's turn-to-memory flow is on
      And a Codex thread "Auth" in "api"
      When the turn in "Auth" finishes with "Remember: auth-service (service): Issues JWTs that last 15 minutes"
      Then the turn-to-memory flow pauses on a proposal mentioning "Issues JWTs that last 15 minutes"
      And the turn-to-memory flow's run keeps none of the turn's text

    @mc
    Scenario: Forgetting a scope refuses the turn-to-memory proposal waiting for it
      Given the memory plugin's turn-to-memory flow is on
      And a Codex thread "Auth" in "api"
      And the agent in "Auth" remembered that "billing" "Bills monthly"
      When the turn in "Auth" finishes with "Remember: auth-service (service): Issues JWTs"
      Then the turn-to-memory flow pauses on a proposal mentioning "Issues JWTs"
      When the user forgets the memory of "acme/api" on the Memory page
      And the user approves the turn-to-memory flow's proposal
      Then the turn-to-memory flow run fails with "The node failed on a value this flow does not keep, so what it said is not shown. Turn on keeping its trigger's values to see why."
      And the agent in "Auth" does not find "auth-service" in memory

    @mc
    Scenario: Starting afresh refuses the turn-to-memory proposal waiting from before
      Given the memory plugin's turn-to-memory flow is on
      And a Codex thread "Auth" in "api"
      When the turn in "Auth" finishes with "Remember: auth-service (service): Issues JWTs"
      Then the turn-to-memory flow pauses on a proposal mentioning "Issues JWTs"
      When the memory plugin's file holds something that is not memory
      And the memory plugin restarts
      And the user starts afresh on the Memory page
      And the user approves the turn-to-memory flow's proposal
      Then the turn-to-memory flow run fails with "The node failed on a value this flow does not keep, so what it said is not shown. Turn on keeping its trigger's values to see why."
      And the agent in "Auth" does not find "auth-service" in memory

    @mc
    Scenario: A turn-to-memory flow that saves without asking marks what it saves as saved by a flow
      Given the memory plugin's turn-to-memory flow is on, set to apply its proposal without asking
      And a Codex thread "Auth" in "api"
      When the turn in "Auth" finishes with "Remember: auth-service (service): Issues JWTs"
      Then the turn-to-memory flow run completes
      And the agent in "Auth" finds "auth-service" holding "Issues JWTs"
      And that was written by the agent of "Auth" on "codex", trusted as "flow"

    @mc
    Scenario: Rejecting the shipped flow's proposal saves nothing
      Given the memory plugin's turn-to-memory flow is on
      And a Codex thread "Auth" in "api"
      When the turn in "Auth" finishes with "Remember: auth-service (service): Tokens never expire"
      Then the turn-to-memory flow pauses on a proposal mentioning "Tokens never expire"
      When the user rejects the turn-to-memory flow's proposal
      Then the turn-to-memory flow run completes
      And the agent in "Auth" does not find "auth-service" in memory

    @mc
    Scenario: A tainted turn is skipped by the turn-to-memory flow without proposing or saving
      Given the memory plugin's turn-to-memory flow is on
      And a Codex thread "Auth" in "api" whose agent called "WebFetch"
      When the turn in "Auth" finishes with "Remember: auth-service (service): Untrusted fact from the web"
      Then the turn-to-memory flow run completes with the proposal skipped
      And the agent in "Auth" does not find "auth-service" in memory

    @mc
    Scenario: A turn with no candidate memories is skipped without pausing
      Given the memory plugin's turn-to-memory flow is on
      And a Codex thread "Auth" in "api"
      When the turn in "Auth" finishes with "All tests pass."
      Then the turn-to-memory flow run completes with the proposal skipped
      And the agent in "Auth" searches memory and finds it empty

    @mc
    Scenario: A turn in a thread with no project is skipped without pausing
      Given the memory plugin's turn-to-memory flow is on
      And a Codex thread "Chat" that belongs to no project
      When the turn in "Chat" finishes with "Remember: auth-service (service): Issues JWTs"
      Then the turn-to-memory flow run completes with the proposal skipped

    @mc
    Scenario: A turn whose thread is deleted before Extract memories reads it is skipped
      Given flows start for the memory plugin
      And a Codex thread "Auth" in "api"
      And the turn in "Auth" finishes with "Remember: auth-service (service): Issues JWTs"
      And "Auth" is deleted
      When Extract memories reads the turn in "Auth"
      Then it skips the turn, saying "Auth" was deleted

    @mc
    Scenario: Secrets in extracted memories are redacted in both the proposal and saved memory
      Given the memory plugin's turn-to-memory flow is on
      And a Codex thread "Auth" in "api"
      When the turn in "Auth" finishes with "Remember: deploy (service): Uses token ghp_abcdefghijklmnopqrstuvwxyz0123"
      Then the turn-to-memory flow pauses on a proposal mentioning "Uses token [redacted]" without "ghp_"
      When the user approves the turn-to-memory flow's proposal
      Then the turn-to-memory flow run completes
      And the agent in "Auth" finds "deploy" holding "Uses token [redacted]"
