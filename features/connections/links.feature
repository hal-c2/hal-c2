# Sources:
#   https://github.com/pingdotgg/t3code/pull/38380
#   https://github.com/pingdotgg/t3code/pull/37825
#   https://github.com/pingdotgg/t3code/pull/39426
#   https://github.com/pingdotgg/t3code/pull/39399
#   https://github.com/pingdotgg/t3code/pull/35546
#   https://github.com/pingdotgg/t3code/pull/27334
#   https://github.com/pingdotgg/t3code/pull/30884
#   https://github.com/pingdotgg/t3code/pull/26944
#   https://github.com/pingdotgg/t3code/pull/31946
#   https://github.com/pingdotgg/t3code/pull/28907
#   https://github.com/pingdotgg/t3code/pull/26737
#   https://github.com/pingdotgg/t3code/pull/28060
#   None in the tree: HalC2.Links, its websocket connection, the hal_c2.link task, the
#   hal-c2.linkEnvironment, hal-c2.unlinkEnvironment and hal-c2.environmentLinks methods, the
#   shell's links form and the desktop's link settings were removed with this decision.
#   Shared domain: cluster.feature holds how two MCs connect; pairing.feature holds the
#   pairing links a client or a joining MC uses.
#   Upstream's cross-environment orchestration, dropped with it:
#   https://github.com/pingdotgg/t3code/pull/16653
#   https://github.com/pingdotgg/t3code/pull/16655
#   https://github.com/pingdotgg/t3code/pull/16684
#   https://github.com/pingdotgg/t3code/pull/16695
#   https://github.com/pingdotgg/t3code/pull/16698
#   https://github.com/pingdotgg/t3code/pull/16719
#   https://github.com/pingdotgg/t3code/pull/17129
#   https://github.com/pingdotgg/t3code/pull/17130
#   https://github.com/pingdotgg/t3code/pull/28491
#   https://github.com/pingdotgg/t3code/pull/28387
#   https://github.com/pingdotgg/t3code/pull/29914
#   https://github.com/pingdotgg/t3code/pull/29847
#   https://github.com/pingdotgg/t3code/pull/29779 (dropped)
#   https://github.com/pingdotgg/t3code/pull/34139 (dropped)
#   https://github.com/pingdotgg/t3code/pull/34208 (dropped)
#   https://github.com/pingdotgg/t3code/pull/28543
#   https://github.com/pingdotgg/t3code/pull/34659
#   https://github.com/pingdotgg/t3code/pull/34721
#
#   https://github.com/pingdotgg/t3code/pull/28876
# Dropped, every scenario: two MCs connect only by clustering (Erlang distribution over
# mutual TLS, cluster.feature). A websocket is how a client talks to its MC, never how one
# MC talks to another, so an MC no longer pairs with an environment outside its cluster and
# relays its clients to it. A machine joins the cluster to be reached; one it cannot join is
# paired by each client directly.
#   https://github.com/pingdotgg/t3code/pull/34870
#   https://github.com/pingdotgg/t3code/pull/36132
#   https://github.com/pingdotgg/t3code/pull/30371

Feature: Linking an MC to environments outside its cluster
  An MC can pair with another MC it is not clustered with and keep that link. Its
  clients then reach the linked environment through it, so a client that only talks to
  its own MC still works with threads that run elsewhere. A link whose token the other
  environment stops accepting says so and waits to be paired again.

  Background:
    Given a running MC
    And another MC "beast" outside the MC's cluster

  @dropped @mc
  Scenario: The user links the MC from its command line
    When the user runs the link task with a pairing link from "beast"
    Then the MC lists "beast" as a linked environment that is online
    And the MC's clients see "beast" among its links

  # Upstream #29779: a linked environment kept the other machine's name from when it was linked,
  # even after that machine was renamed.
  @dropped @mc
  Scenario: A linked environment shows the other machine's name after it is renamed
    Given the MC is linked to "beast"
    When "beast" is renamed "forge" and restarts
    Then the MC lists the link as "forge"

  @dropped @mc
  Scenario: A pairing link that was already used is refused
    Given a pairing link from "beast" that was already used
    When the user links the MC with it
    Then linking is refused because the pairing link is invalid or expired
    And the MC has no links

  @dropped @mc
  Scenario: A client runs a terminal on a linked environment through its MC
    Given the MC is linked to "beast"
    When a client of the MC attaches a terminal on "beast"
    And it types "echo linked" and a return in that terminal
    Then it receives "linked" from the terminal on "beast"

  @dropped @mc
  Scenario: A client follows a linked environment's terminals through its MC
    Given the MC is linked to "beast"
    And a client of the MC follows the terminals on "beast"
    When a client of the MC attaches a terminal on "beast"
    Then the client following them sees the new terminal

  @dropped @mc
  Scenario: A client follows a thread on a linked environment through its MC
    Given the MC is linked to "beast"
    And a thread that lives on "beast"
    When a client of the MC follows that thread by its environment
    Then it receives the thread's snapshot and goes live
    And a change to the thread on "beast" reaches the client

  @dropped @mc
  Scenario: A client resumes a linked environment's thread from the offset it last saw
    Given the MC is linked to "beast"
    And a thread that lives on "beast"
    And a client of the MC followed that thread by its environment and stopped
    And the thread on "beast" changed since
    When the client follows that thread again from the offset it last saw
    Then it receives only the change it missed, then goes live

  # Shapes and RPCs named by environment go where HalC2.Links.route/1 says: this MC, a
  # cluster member, or a link. Which shapes may be named so is recorded in
  # parity/protocol.feature.
  @dropped @mc
  Scenario: A client follows a linked environment's git status through its MC
    Given the MC is linked to "beast"
    And a git checkout on "beast"
    When a client of the MC follows the status of that checkout on "beast"
    Then it receives the checkout's status from "beast"
    And a change in that checkout on "beast" reaches the client

  @dropped @mc
  Scenario: A client runs a git action on a linked environment through its MC
    Given the MC is linked to "beast"
    And a git checkout on "beast" with a file that is not committed
    When a client of the MC commits it with a git action on "beast"
    Then the client sees the git action start and finish
    And the commit is in the checkout on "beast"

  @dropped @mc
  Scenario: A client follows a linked environment's config through its MC
    Given the MC is linked to "beast"
    When a client of the MC asks for the config of "beast"
    Then it receives the config of "beast" with its providers and editors

  # The desktop's clone toasts follow a clone started on a linked environment this way.
  @dropped @mc
  Scenario: A client follows a linked environment's project clones through its MC
    Given the MC is linked to "beast"
    And a client of the MC follows the project clones of "beast"
    When a client of the MC starts cloning a repository on "beast"
    Then the client is told of that clone by "beast"

  @dropped @mc
  Scenario Outline: A client calls <method> on a linked environment through its MC
    Given the MC is linked to "beast"
    And a git checkout on "beast"
    When a client of the MC calls <method> on that checkout on "beast"
    Then it receives <answer> from "beast"

    Examples:
      | method               | answer                    |
      | vcs.listRefs         | the checkout's branches   |
      | projects.listEntries | the checkout's files      |
      | projects.readFile    | the file's contents       |
      | projects.searchEntries | the files matching a query |

  # The desktop's right panel and thread menus reach a linked thread this way.
  @dropped @mc
  Scenario: A client changes and reads a thread on a linked environment through its MC
    Given the MC is linked to "beast"
    When a client of the MC creates a thread on "beast" and renames it
    Then the thread on "beast" has the new title
    And the client reads the thread's diff from "beast"
    And none of it ran on the MC

  # "beast-2" stands for a member of the cluster of "beast" that this test cannot run: it
  # is listed on "beast" and never answers, so "beast" saying that its MC is
  # unavailable shows that the request reached "beast" and was routed there.
  @dropped @mc
  Scenario: A client reaches another MC of a linked cluster through the link
    Given "beast" has a cluster member "beast-2"
    And the MC is linked to "beast"
    When a client of the MC calls "beast-2"
    Then "beast" answers that the MC of "beast-2" is unavailable
    And a client of the MC that follows the status of a checkout on "beast-2" is told the same

  @dropped @mc
  Scenario: A member that joins a linked cluster is reached once its shell lists it
    Given the MC is linked to "beast"
    And a client of the MC follows the shell with its links' rows
    When "beast" gains a cluster member "beast-2"
    And the client sees "beast-2" under the link to "beast"
    And a client of the MC calls "beast-2"
    Then "beast" answers that the MC of "beast-2" is unavailable

  @dropped @mc
  Scenario: A request for a linked environment that is down fails at once
    Given the MC is linked to "beast"
    When "beast" stops
    And the MC lists "beast" as a linked environment that is unreachable
    Then a client of the MC calling "beast" is told "beast" is unreachable
    And a client of the MC that follows the status of a checkout on "beast" is told "beast" is unreachable

  # The MC checks its own client's scopes, and the linked environment checks the link's.
  @dropped @mc
  Scenario: A link reaches only what its pairing grants on the other side
    Given the MC is linked to "beast" with only orchestration:read
    And a git checkout on "beast" with a file that is not committed
    When a client of the MC commits it with a git action on "beast"
    Then "beast" refuses the git action saying orchestration:operate is required

  # So a client can show what it may only view there as read-only.
  @dropped @mc
  Scenario: A link lists what its pairing grants on the other side
    Given the MC is linked to "beast" with only orchestration:read
    When a client of the MC asks for the shell
    Then its link to "beast" lists orchestration:read as its only scope

  # Upstream #37825: a pairing code made for a peer link could be spent for something else or for more access.
  # Dropped with linked environments above: MCs join only by clustering, so no pairing code is made for a link.
  @dropped @mc
  Scenario: A pairing code made for a link pairs only that link with the access it was made for
    Given a pairing code was made so "beast" could be linked with read access
    When the code is used to pair a device, or to link with more than read access
    Then it is refused
    And a code the user made by hand still links an older environment

  @dropped @mc
  Scenario: A client needs the same scope for a linked environment as for its own MC
    Given the MC is linked to "beast"
    And a device paired with the MC with only orchestration:read
    When the device starts a git action on "beast"
    Then the MC refuses the device saying orchestration:operate is required

  @dropped @mc
  Scenario: A link survives the MC restarting
    Given the MC is linked to "beast"
    When the MC restarts
    Then the MC lists "beast" as a linked environment that is online

  @dropped @mc
  Scenario: A removed link no longer reaches the environment
    Given the MC is linked to "beast"
    When the user removes the link to "beast"
    Then the MC has no links
    And a client of the MC calling "beast" is told the environment is unknown

  # Lending: the desktop shell passed its page's saved environments to the MC, which held the
  # links only in memory. Dropped before links were.
  @dropped @mc
  Scenario: A client lends the MC the access it already has
    Given a client of the MC that already has access to "beast"
    When it lends that access to the MC
    Then the MC lists "beast" as a linked environment that is online
    And a client of the MC attaches a terminal on "beast"

  @dropped @mc
  Scenario: Lent access lasts only while the MC runs
    Given a client of the MC that already has access to "beast"
    And it lends that access to the MC
    When the MC restarts
    Then the MC has no links

  @dropped @mc
  Scenario: Taking lent access back leaves a paired link alone
    Given the MC is linked to "beast"
    And a client of the MC that already has access to "beast"
    When it lends that access to the MC
    And it takes that access back
    Then the MC lists "beast" as a linked environment that is online

  @dropped @mc
  Scenario: Taking lent access back removes the link
    Given a client of the MC that already has access to "beast"
    And it lends that access to the MC
    When it takes that access back
    Then the MC has no links

  @dropped @mc
  Scenario: A link whose token is no longer accepted waits to be paired again
    Given the MC is linked to "beast"
    When "beast" revokes every paired client
    Then the MC lists "beast" as a linked environment whose access is refused
    And a client of the MC calling "beast" is told to pair it again

  # Upstream #39399: a link renews its 30 days whenever it is used.
  # Dropped: HAL-C2 has no linked environments; MCs connect only by clustering, where a member does
  # not expire.
  @dropped @mc
  Scenario: A link stays valid for 30 days after it was last used
    Given the MC was linked to "beast" 29 days ago
    When the MC calls "beast" through the link
    Then the link is valid for another 30 days on both machines
    But a link nobody used for 30 days has to be paired again

  @dropped @mc
  Scenario: Pairing a refused link again brings it back online
    Given the MC is linked to "beast"
    And "beast" revokes every paired client
    And the MC lists "beast" as a linked environment whose access is refused
    When the MC is linked to "beast"
    Then the MC lists "beast" as a linked environment that is online

  @dropped @mc
  Scenario: A link to an environment that stops answering is reported unreachable
    Given the MC is linked to "beast"
    When "beast" stops
    Then the MC lists "beast" as a linked environment that is unreachable

  # Upstream #29914: a linked environment that refused one tool call was marked as failing;
  # dropped with links, as machines in the cluster need none.
  @dropped @mc
  Scenario: A linked environment that refuses one call is still listed as answering
    Given the MC is linked to "beast"
    When an agent's call through the link is refused by "beast"
    Then the agent gets the refusal with "beast"'s own code
    And the MC still lists "beast" as a linked environment that answered

  @dropped @shared
  Scenario: The user links the MC from its connection settings
    Given the user has a pairing link from "beast"
    When the user adds it as a linked environment in the connection settings
    Then the connection settings list "beast" as linked and online
    And the user can remove the link there

  # A client that asks for the shell with its links' rows ("links": true) gets each linked
  # environment's MCs and rows under its link, since a linked environment's MC names can
  # collide with the cluster's; nothing is merged into the cluster's own rows. The MC
  # follows a linked environment's shell only while some client asks for it.
  @dropped @mc @desktop
  Scenario: A client sees a linked environment's threads in its MC's shell
    Given the MC is linked to "beast"
    And a thread that lives on "beast"
    When a client of the MC asks for the shell with its links' rows
    Then the thread is listed under the link to "beast"
    And the MC of "beast" is listed online under its link
    And none of the rows of "beast" are among the cluster's own

  @dropped @mc @desktop
  Scenario: A change to a linked thread reaches the client as that row alone
    Given the MC is linked to "beast"
    And a thread that lives on "beast"
    And a client of the MC follows the shell with its links' rows
    When the thread on "beast" is renamed to "Renamed on beast"
    Then the client receives only that thread's new row under the link to "beast"

  @dropped @mc @desktop
  Scenario: A linked environment's threads stay listed as offline while it is unreachable
    Given the MC is linked to "beast"
    And a thread that lives on "beast"
    And a client of the MC follows the shell with its links' rows
    When "beast" becomes unreachable
    Then the client is told the MC of "beast" is offline under its link
    And a client of the MC that asks for the shell with its links' rows sees the thread under the link to "beast", offline

  @dropped @mc @desktop
  Scenario: Removing a link takes its threads out of the shell
    Given the MC is linked to "beast"
    And a thread that lives on "beast"
    And a client of the MC follows the shell with its links' rows
    When the user removes the link to "beast"
    Then the client's links no longer include "beast"
    And the MC no longer follows the shell of "beast"

  @dropped @mc
  Scenario: A client that does not ask for its links' rows gets the shell as before
    Given the MC is linked to "beast"
    And a thread that lives on "beast"
    When a client of the MC asks for the shell
    Then its links carry only their environment, origin, granted scopes and whether they are online
    And the MC does not follow the shell of "beast"

  @dropped @mc
  Scenario: The MC lets go of a linked environment's shell once no client asks for its rows
    Given the MC is linked to "beast"
    And a client of the MC follows the shell with its links' rows
    When the client stops following the shell
    Then the MC no longer follows the shell of "beast"

  # Upstream #16655: an environment linked to another called the other's MCP tools as its outside
  # agent. Machines in the cluster reach each other's threads without a link.
  @dropped @mc
  Scenario: The MC links to another environment's agent tools
    When the user links the MC to "beast" with a pairing code and an access level
    Then the MC can call the agent tools of "beast" as an outside agent
    And "beast" lists the link among its connections, where it can be revoked

  # Upstream #16653: a link's calls carried the calling agent's own limits in a header.
  @dropped @mc
  Scenario: Work a link starts runs within the calling agent's modes
    Given the MC is linked to "beast" at full access
    When an agent in plan mode on the MC launches work on "beast" through the link
    Then the work on "beast" runs in plan mode or narrower

  # Upstream #16684: every agent tool that named a thread, project or queue took an environment.
  @dropped @mc
  Scenario: An agent works on a linked environment's threads through its usual tools
    Given the MC is linked to "beast"
    When an agent on the MC reads a thread of "beast" by naming "beast"
    Then the call is forwarded to "beast" and answered from there

  # Upstream #16695: work a link started below full access could not steer the user's own threads
  # or change the other environment's projects and settings.
  @dropped @mc
  Scenario: Work a link starts stays within its link
    Given the MC is linked to "beast" below full access
    When work the link started tries to steer a thread the user started on "beast"
    Then it is refused

  # Upstream #16698: Connections listed linked environments, and threads named the environment
  # that started them.
  @dropped @shared
  Scenario: Linked environments are listed in Connections
    Given the MC is linked to "beast"
    When the user opens Connections
    Then "beast" is listed as a linked environment that can be forgotten
    And threads a link started name the environment that started them

  # Upstream #16719: a linked environment ran a delegated task; machines in the cluster need no link.
  @dropped @mc
  Scenario: A task is delegated to a linked environment
    Given the MC is linked to "beast" and both have a project of github.com/acme/shop
    When an agent delegates a task to "beast"
    Then the task runs in "beast"'s copy of the project
    And the agent is woken by its result as for a local task

  # Upstream #38380: settling a thread ends its waiting link card, as archiving did; dropped with links.
  # Upstream #17129: the agent set up a link itself, asking with a card for the machine and access.
  # Upstream #28491: a link card nobody answered stops marking the thread as waiting for input once
  # the user writes in it again; dropped with links, as machines in the cluster need none.
  # Upstream #28387: asking again for a link that has since been made closes the waiting card.
  # Upstream #29847: a link card the user moved past kept the thread from settling on its own.
  @dropped @mc @shared
  Scenario: An agent asks to link to another environment
    When the user asks the agent to delegate the work to "my box"
    Then the thread shows a card asking which machine to link and with what access
    And the agent goes on once the user approves the link

  # Upstream #17130: a machine could be @-mentioned so the agent could link to it and delegate there.
  @dropped @shared
  Scenario: The user mentions a machine to link it
    When the user writes "hand this off to my @beast" and chooses the machine "beast"
    Then the agent is told which environment "beast" is, so it can link to it and delegate there

  # Upstream #26737: turning linked environments on or off reloads the tools of running agent sessions.
  # Dropped to follow upstream.
  @dropped @mc
  Scenario: Turning linking on or off updates a running agent's tools at its next turn
    Given an agent session started while linking was off
    When the user turns linking on and sends the next message
    Then the agent has the linking tools in the same conversation

  # Upstream #28060: linking a peer whose certificate was rejected said nothing answered. Dropped to follow upstream.
  @dropped @mc
  Scenario: Linking a peer whose certificate is rejected names the certificate
    When the user links "beast" and its HTTPS certificate is rejected
    Then the error names "beast"'s address and the certificate problem
  # Upstream #34139: a link request named the machine only from addresses the app already knew
  # for it, and any other address needed a pasted pairing code. Dropped with linking: a client
  # pairs with each MC itself.
  @dropped @mc
  Scenario: A link request names the machine only from an address the app knows for it
    Given the MC knows "beast" at its reported and saved addresses
    When a link request arrives for an address the MC does not know
    Then the link needs a pasted pairing code

  # Upstream #34208: one dropped probe listed a live linked peer as unreachable, because its
  # single retry fired inside the same network drop. Dropped with linking.
  @dropped @mc
  Scenario: A linked environment is not called unreachable for one dropped probe
    Given the MC is linked to "beast"
    When one probe of "beast" fails during a brief network drop
    Then "beast" is still listed as online
  # Upstream #28543: listing linked environments probed each address in turn, so one asleep peer
  # held the list for ten seconds an address. Dropped: no linked environments.
  @dropped @mc
  Scenario: Listing linked environments does not wait on one that is asleep
    Given the MC is linked to "beast" and "beast" is asleep
    When a client lists the MC's linked environments
    Then the list arrives without waiting on "beast"
    And "beast" is shown as unreachable
  # Upstream #34659: the Android "Link a machine" sheet did not scroll when its content exceeded
  # the viewport. Dropped because HAL-C2 has no linked environments; MCs connect only by clustering.
  @dropped @mobile
  Scenario: The Link a machine sheet scrolls on Android
    Given the user opens the Link a machine sheet on a small Android screen
    Then the sheet's contents can be scrolled to reach its controls

  # Upstream #34721: messages forwarded via t3_thread_send to a linked environment carried the
  # calling thread in a T3-Sender-Thread header so the receiver named the sending thread instead of
  # "Agent". Dropped because HAL-C2 has no linked environments; MCs connect only by clustering.
  @dropped @mc @shared
  Scenario: A message forwarded from a linked environment names the sending thread
    Given an agent sends a message to a thread on a linked environment
    Then the receiving thread displays the sending thread's title and offers to open it
  # Upstream #34870: a parent thread with a delegated task on a linked environment was trimmed
  # out of shell snapshots once it was an older settled thread or idle subagent, stranding the
  # task as a top-level row.
  # Dropped: HAL-C2 has no linked environments; clustered machines sync threads directly.
  @dropped @mc
  Scenario: A parent thread with a task on a linked environment stays in trimmed shell snapshots
    Given a settled parent thread older than the newest 25 has a task delegated to a linked environment
    When a client requests a trimmed shell snapshot
    Then the parent thread stays in the snapshot so the remote task remains nested under it

  # Upstream #30884: linking says why each address failed discovery.
  # Dropped because MCs join by clustering only.
  @dropped @mc @shared
  Scenario: Failed discovery explains each linked address
    When the MC cannot discover a linked environment at any suggested address
    Then the user sees which failure occurred at each address

  # Upstream #26944: end obsolete link cards after a matching retry succeeds.
  # MCs join by clustering and have no link requests.
  @dropped @mc @shared
  Scenario: A successful link retry resolves older matching requests
    Given a thread is waiting to link a machine by name
    When a second request for the same machine and access succeeds
    Then the earlier request stops asking for input

  # Upstream #31946: thread_not_found points agents at linked environments.
  # MCs join through clustering and have no environment links.
  @dropped @mc
  Scenario: A missing thread suggests checking linked environments
    Given an agent has access to a linked environment
    When it requests an unknown thread without naming the environment
    Then the error suggests checking the linked environments

  # Dropped with linked environments above: HAL-C2 connects machines through clustering
  # rather than peer links, so PeerLinks secret resolution races do not exist.
  # Upstream #36132: unlinking a peer mid-resolve reported a lost credential instead of unknown_link.
  @dropped @mc
  Scenario: A peer link forgotten mid-resolve reports that it is not linked
    Given a delegated task is resolving a peer link while the link is unlinked
    Then resolution reports that the machine is not linked rather than a lost credential

  # Dropped with linked environments above: HAL-C2 has no Labs toggle or link tools for
  # linked environments because MCs join only by clustering.
  # Upstream #30371: orchestration instructions told agents to point users to Settings > Labs when
  # linked environments are turned off.
  @dropped @mc
  Scenario: Agents point to Settings Labs when linked environment tools are hidden
    Given linked environments are disabled in Labs
    When a user asks an agent to delegate work to another machine
    Then the agent points the user to Settings > Labs to enable linked environments

  # Upstream #28876: linked-environment MCP calls had no handshake deadline and hung for five minutes while Settings still showed the peer as reachable.
  # Dropped with linked environments above: MCs in a cluster forward no MCP calls to each other,
  # so there is no handshake to stall.
  @dropped @mc
  Scenario: Peer MCP calls fail fast when a peer stalls the MCP handshake
    Given a peer MC accepts a connection for a forwarded MCP call but stalls before answering the handshake
    When an agent invokes a tool targeting that peer
    Then the call fails promptly once the handshake deadline expires instead of hanging for minutes
    And the peer's reachability status reflects the failure

  # Upstream #27334: work asked for above a linked environment's access was refused in words that
  # blamed the parent thread's mode.
  # Dropped with linked environments above: a cluster has no access level per machine to go over.
  @dropped @mc
  Scenario: Work above a linked environment's access is refused naming the link
    Given the MC is linked to "beast" with auto-accept-edits access
    When an agent starts a task on "beast" in full access
    Then the task is refused before anything is sent, naming "beast" and the access it was linked with

  # Upstream #35546: every call to a linked environment waited out a first address that was silent.
  # Dropped with linked environments above: cluster members hold one connection to each other.
  @dropped @mc
  Scenario: A call to a linked environment uses the first address that answers
    Given the MC is linked to "beast" by two addresses and the first is silent
    When an agent calls a tool on "beast"
    Then the call goes to the address that answers without waiting out the first

  # Upstream #28907: Linked environments refreshed when opened so links made via CLI or another
  # device appeared without reloading. Dropped because HAL-C2 has no linked environments; MCs
  # connect only by clustering.
  @dropped @shared
  Scenario: Opening Linked environments refreshes links created outside the client
    Given another client or CLI created a peer link to a second environment
    When the user opens Linked environments in Settings
    Then the newly linked environment appears without reloading

  # Upstream #39426: link every machine the app knows, or a file of pairing codes, in one step.
  # Dropped: HAL-C2 has no linked environments; a machine joins the cluster once and reaches every
  # member.
  @dropped @mc @shared
  Scenario: The user links several environments at once
    Given the app is paired with "nucbox", "mbp" and "macmini"
    When the user links "nucbox" to the other two in one step
    Then the result is shown for each machine
    And trying again links only the machines that failed
