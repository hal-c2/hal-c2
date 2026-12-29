# Sources:
#   apps/server-ex/lib/hal_c2/cluster.ex (identity, members, joining, switching off, runtime TLS distribution)
#   apps/server-ex/lib/hal_c2/cluster/epmd.ex (member names to addresses, no port mapper)
#   apps/server-ex/lib/hal_c2/cluster/discovery.ex (reconnecting, strategies, giving up on a member, reconnect)
#   apps/server-ex/lib/hal_c2/cluster/tailscale.ex, cluster/static.ex (discovery strategies)
#   apps/server-ex/lib/hal_c2/tailscale_serve.ex (invites over Tailscale Serve)
#   apps/server-ex/lib/hal_c2/cluster/command.ex, lib/mix/tasks/hal_c2.cluster.ex (status, invite, join, remove)
#   apps/server-ex/rel/env.sh.eex, mise-tasks/mc/_default (boot flags)
#   apps/server-ex/lib/hal_c2/shell.ex (cluster-wide sidebar, offline peers)
#   apps/server-ex/lib/hal_c2/environment.ex (descriptor cluster list)
#   apps/server-ex/lib/hal_c2/web/router.ex (/api/cluster, /.well-known/hal-c2/environment, forwarded uploads)
#   apps/server-ex/lib/hal_c2/rpc.ex, packages/contracts/src/cluster.ts (cluster.status/invite/join/remove/switch/reconnect/update)
#   apps/server-ex/lib/hal_c2/upgrade.ex (update_members: members take this MC's version from it)
#   apps/server-ex/lib/hal_c2/rpc.ex (hal-c2.createPairingLink), apps/server-ex/lib/hal_c2/web.ex (address/1:
#     the address an invite or a pairing link names)
#   apps/tui/src/host/clusterState.ts, apps/tui/src/host/settingsState.ts (the terminal's cluster)
#   apps/tui/src/clusterClient.ts (one list over the cluster's machines, a project keyed by its machine)
#   packages/client-runtime/src/v3/session.ts (mcMembers: the sidebar stream says when a machine comes or goes)
#   apps/desktop-qt/src/ClusterController.cpp, packages/qml/HalC2/Bricks/ClusterSettings.qml (the desktop's cluster)
#   apps/server-ex/lib/hal_c2/devices/proxy.ex (device hub of any MC)
#   apps/server-ex/lib/hal_c2/settings.ex, settings/shared.ex, keybindings.ex (settings that
#     follow the person: which are shared, stamped records, gossip with the member table)
#   apps/server-ex/lib/hal_c2/web/protocol.ex, web/socket.ex (streams by MC or by environment)
#   apps/server-ex/lib/hal_c2/streams/server.ex, streams/relay.ex (a subscriber on another member)
#   packages/client-runtime/src/v3/clusterSocket.ts (one socket per cluster)
#   packages/client-runtime/src/v3/clusterMembers.ts (registering members that join later)
#   packages/client-runtime/src/connection/compatibility.ts (descriptorServesEnvironment)
#   apps/desktop/shell/src/store.rs (a member listed by the shell's own MC and a saved environment's link)

Feature: Clustering one person's machines
  MCs on one person's machines form a cluster. A machine joins with an invite from
  any member, over whatever network reaches it: a LAN, a tailnet, another VPN. Members pin
  each other's certificates and talk over mutually authenticated TLS, and a client paired
  with any member reaches every member's environment through that one connection. Nobody
  sets up MC names, cookies, boot flags or certificates, and nothing restarts.

  @mc
  Scenario: An MC is ready to cluster without any setup
    When an MC starts
    Then it has its own certificate, named after its environment
    And it listens for members over TLS on the cluster port without a port mapper
    And its cluster has only itself

  @mc
  Scenario: A machine joins another with a cluster invite
    Given two MCs that are not clustered
    When the user joins the second to the first with a cluster invite from the first
    Then each lists the other as a member
    And they are connected without restarting
    And the command lists both machines as connected

  # Naming the certificate is not enough: only a cluster invite can add a machine,
  # whatever scopes an ordinary pairing link grants.
  @mc
  Scenario: A pairing link that names the certificate does not join a cluster
    Given two MCs that are not clustered
    When the user joins the second with an admin pairing link from the first that names the first's certificate
    Then the join is refused because the link cannot add machines
    And neither lists the other

  @mc
  Scenario: An invite names the machine it is from
    Given two MCs that are not clustered
    When the first makes a cluster invite
    Then the invite carries the fingerprint of the first's certificate

  # Opening a link sends the server, and any proxy before it, all of it up to the `#`,
  # and they log it.
  @mc
  Scenario: A cluster invite keeps its secret out of the address a server sees
    Given two MCs that are not clustered
    When the first makes a cluster invite
    Then nothing of the invite is in the part of its link a browser sends

  @mc
  Scenario: The command an invite prints can be pasted into a shell
    Given two MCs that are not clustered
    When the user runs the command an invite from the first prints on a computer
    Then the service is given the whole link

  # An MC from before the token moved to the fragment still hands these out.
  @mc
  Scenario: A cluster invite with its token in the query still joins
    Given two MCs that are not clustered
    When the user joins the second with an invite from the first that has its token in the query
    Then each lists the other as a member

  @mc
  Scenario: A link that holds two different invites is refused
    Given two MCs that are not clustered
    When the user joins the second with an invite from the first that has another token in the query
    Then the join is refused because the link holds two different invites
    And neither lists the other
    And the invite itself is not spent

  # Two MCs on one machine, such as an installed one and a development one, share its
  # tailnet name, and only one of them can have the default HTTPS port.
  @mc
  Scenario: An invite over Tailscale takes another port when another MC holds the default one
    Given two MCs that are not clustered
    And Tailscale serves the second at the machine's tailnet HTTPS name
    When the first makes a cluster invite over Tailscale
    Then the invite points at the tailnet name on the first's own port
    And the tailnet HTTPS name still reaches the second

  # A link that names no certificate gives the joining machine nothing to check the answer
  # against, so whoever answers it could name any machines as members.
  @mc
  Scenario: Only a cluster invite joins a cluster
    Given two MCs that are not clustered
    When the user joins the second with an admin pairing link from the first that names no certificate
    Then the join is refused because the link is not a cluster invite

  @mc
  Scenario: A machine that answers an invite in another's place is not trusted
    Given two MCs that are not clustered
    When the user joins the second with an invite from the first that names another certificate
    Then the join is refused because the machine that answered is not the one the invite is from
    And the second lists no other member

  @mc
  Scenario: A joining machine takes the other members from the cluster, not from the answer to its invite
    Given two MCs that are not clustered
    When the second joins with an invite from the first whose answer was changed on the way to add a machine
    Then the second connects to the first
    And the second does not list the added machine

  @mc
  Scenario: An MC started without cluster support refuses to join
    Given an MC started without the cluster boot flags
    When the user joins it to another machine
    Then the join is refused saying the MC was not started for clustering

  @mc
  Scenario: A client joins its machine to another's cluster and removes it again
    Given two MCs that are not clustered
    When a client of the first asks it for a cluster invite
    And a client of the second joins it with that invite
    Then the client sees both machines connected
    When a client of the first removes the second
    Then the client sees the first alone again

  @mc
  Scenario: A client with access and terminal scopes joins its machine over HTTP
    Given two MCs that are not clustered
    When a client with access and terminal scopes asks the first for a cluster invite over HTTP
    And a client with access and terminal scopes joins the second with that invite over HTTP
    Then the client sees both machines connected

  # A link is the address with the invite after it. One that no link can be built from
  # would spend the one-time invite on a link the other machine cannot use.
  @mc
  Scenario: A cluster invite refuses an address no working link can be built from
    Given two MCs that are not clustered
    When the user asks the first for a cluster invite at each of these addresses:
      | box:3780                |
      | ftp://box:3780          |
      | http://                 |
      | http://box:3780/hal-c2  |
      | http://box:3780/?a=1    |
      | http://box:3780/#top    |
      | http://ana@box:3780     |
    Then each is refused, saying what a valid address looks like
    And the first has made no invite

  @mc
  Scenario: A client's cluster invite refuses an address no working link can be built from
    Given two MCs that are not clustered
    When a client of the first asks it for a cluster invite at "box:3780"
    Then the client is told what a valid address looks like
    And the first has made no invite

  @mc
  Scenario: Cluster changes require access management and terminal operation
    Given two MCs that are not clustered
    When a client paired with a standard link asks the first for a cluster invite
    Then the MC refuses both, saying access is required

  @mc
  Scenario: Access management without terminal operation cannot change the cluster
    Given two MCs that are not clustered
    When a client paired for access management without terminal operation asks the first for a cluster invite
    Then the MC refuses saying terminal operation is required

  @mc
  Scenario: A machine that joins one member reaches every member
    Given a cluster of two members
    When a third machine joins through the second member
    Then all three are connected to each other

  @mc
  Scenario: An MC that is not a member is turned away
    Given a member of a cluster and an MC that never joined it
    When the MC tries to connect to the member
    Then the TLS handshake fails
    And it never joins the cluster

  # Each member's certificate is pinned for that member alone: a member, or anyone who
  # took its key, cannot use it to pass as another member.
  @mc
  Scenario: A pin presented by another node is refused
    Given a cluster of three members
    And the third is offline
    When a machine holding the second's certificate connects to the first as the third
    Then the first refuses it
    And the first logs that it refused a machine claiming to be the third

  @mc
  Scenario: Members find each other again after restarting
    Given a cluster of two members
    When both restart
    Then they connect again at the addresses they reported

  # Two MCs on one machine (the installed one and a developer's) cannot both have the
  # cluster port. An update restarts every member at once, so the one without it has
  # to come back where the others last reached it.
  @mc
  Scenario: Members that could not have the cluster port keep the ports they took
    Given a cluster of two members that found the cluster port taken
    When both restart
    Then they connect again on the ports they took

  # An update can move a member onto the cluster port (a release's own one, or one that
  # was taken before), where the others never recorded it. With no tailnet and no
  # HAL_C2_PEERS, the hosts they recorded are all they have to look at.
  @mc
  Scenario: Members that move to the cluster port are found at the hosts they had
    Given a cluster of two members that found the cluster port taken
    When the cluster port is free again and both restart
    Then they connect again on the cluster port

  @mc
  Scenario Outline: A discovery strategy finds a member the others lost track of
    Given a cluster of two members whose recorded addresses are out of date
    And <strategy> lists the second member's address
    When the first member looks for its peers
    Then it connects to the second member within about ten seconds

    Examples:
      | strategy     |
      | the tailnet  |
      | HAL_C2_PEERS |

  # Members connect whatever HAL-C2 version they run, a build from a checkout with
  # uncommitted changes included: a sidebar that loses a machine, and a member nobody
  # can reach to update, are worse than a message the other version does not know,
  # which its receiver ignores.
  @mc
  Scenario: Members on different HAL-C2 versions connect
    Given a cluster of two members
    When the second restarts on another HAL-C2 version
    Then the two are connected
    And each lists the other as connected, with the version it runs

  @mc
  Scenario: A member that moves to another version in place stays connected
    Given a cluster of two members
    When the first moves to another HAL-C2 version in place
    Then the two stay connected
    And the second lists the first as connected, with the version the first moved to

  @mc
  Scenario: A machine on another HAL-C2 version can join
    Given two MCs that are not clustered, the second on another HAL-C2 version
    When the user joins the second to the first with a cluster invite from the first
    Then each lists the other as a member
    And they are connected without restarting

  @mc
  Scenario: A member removed from the cluster can no longer connect
    Given a cluster of three members
    When the user removes the third member on the first
    Then no member admits the third any more
    And the first two stay connected

  # A member's cluster process can restart while its connections stay up, so no member
  # connects anew to tell it what changed. Members also send each other the list every
  # half minute.
  @mc
  Scenario: A member whose cluster process restarted learns of a removal it missed
    Given a cluster of three members
    And the third is offline
    And the second's cluster process is down
    When the user removes the third member on the first
    And the second's cluster process starts again
    Then the second no longer lists the third

  @mc
  Scenario: A removed member's projects and threads leave the sidebar
    Given a cluster of three members
    And the first two list a project of the third
    When the user removes the third member on the first
    Then the first two no longer list the third or its project

  # Switching a member off is a removal every member keeps listing: one MC alone could
  # not stay apart from a member the others connect it to. Switched on, it is admitted
  # again from what was kept.
  @mc
  Scenario: A member switched off stays listed and is cut off from every member
    Given a cluster of three members
    When a client of the first switches the third off
    Then no member connects to the third any more
    And the first two stay connected
    And the first two list the third as switched off

  @mc
  Scenario: A switched-off member's projects and threads come back when it is switched on
    Given a cluster of three members
    And the first two list a project of the third
    When a client of the first switches the third off
    Then the first two no longer list the third or its project
    When a client of the first switches the third on
    Then all three are connected to each other
    And the first two list the third's project again

  @mc
  Scenario: A switched-off member is switched on, not reconnected
    Given a cluster of three members
    When a client of the first switches the third off
    And a client of the first asks it to reconnect the third
    Then the request is refused saying "That machine is switched off. Switch it on first."

  # Members are tried every ten seconds; one not reached for five minutes is tried only
  # every five minutes after, until a client asks for it.
  @mc
  Scenario: A member that cannot be reached for minutes is offline until a client asks to reconnect
    Given a cluster of three members
    And a client follows the first's shell
    And the third is offline
    When the first has failed to reach the third for five minutes
    Then the client is told the first stopped trying the third
    And the first lists the third as offline
    When a client of the first asks it to reconnect the third
    Then the client is told the first is trying the third again
    And the first does not list the third as offline

  @mc
  Scenario: The sidebar lists every member's projects and threads
    Given a client connected to one member of a two-machine cluster
    When it follows the shell
    Then it sees projects and threads from both machines
    And each row names the machine it lives on

  @mc
  Scenario: A member going offline keeps its rows, marked offline
    Given a client follows the shell of a two-machine cluster
    When the other machine goes to sleep
    Then its threads stay listed
    And they are marked offline

  @mc
  Scenario: A member coming back is marked online again
    Given a member's rows are marked offline
    When that member reconnects
    Then its rows are marked online

  @mc
  Scenario: The environment descriptor lists the cluster
    When a client reads a member's environment descriptor
    Then it lists every member's environment id and label

  @mc
  Scenario: A thread on another member streams through the connected MC
    Given a client connected to the first member
    When it follows a thread that lives on the second member
    Then the thread streams over the client's one socket

  @mc
  Scenario: A client whose relay on another member fails follows the thread again
    Given a client connected to the first member
    And it follows a thread that lives on the second member
    When the second member's relay to the client fails
    Then the client is told to resync the thread and follows it again
    And the thread streams over the client's one socket

  # Parting drops every watch on the other member; without this, what a client showed
  # of it (a plugin's topic, its settings) would stay as it was at the parting.
  @mc
  Scenario: A client watching another member watches it again once the members meet again
    Given a client connected to the first of two members that can lose each other
    And it watches the second member's settings
    When the members lose each other, the second's settings change and they meet again
    Then the client is told to resync what it watches of the second member
    And watching it again shows the settings as they are now

  # An upgrade in place keeps the socket, and with it watches a parting ended under the older code.
  @mc
  Scenario: A client whose watches a parting ended watches again as its MC is upgraded in place
    Given a client connected to the first of two members that can lose each other
    And it watches the second member's settings
    And its socket is from before sockets heard members come back
    When the members lose each other, the second's settings change and they meet again
    And the client's MC is upgraded in place
    Then the client is told to resync what it watches of the second member
    And watching it again shows the settings as they are now

  # Going back in place keeps the socket too, and older code stops it hearing members.
  @mc
  Scenario: A client watches again as its MC is upgraded in place again after going back
    Given a client connected to the first of two members that can lose each other
    And it watches the second member's settings
    And older code stopped its socket hearing members come back
    When the members lose each other, the second's settings change and they meet again
    And the client's MC is upgraded in place
    Then the client is told to resync what it watches of the second member
    And watching it again shows the settings as they are now

  @mc
  Scenario: A client's lost terminal is attached again as its MC is upgraded in place
    Given a client connected to the first of two members that can lose each other
    And it follows a terminal on the second member
    And older code stopped its socket hearing members come back
    When the members lose each other, the terminal is lost and they meet again
    And the client's MC is upgraded in place
    Then the client is told to attach the second member's terminal again

  @mc
  Scenario: A client follows a thread on another member by its environment
    Given a client connected to the first member
    When it follows a thread that lives on the second member by that member's environment
    Then the thread streams over the client's one socket

  # A phone paired with the laptop its user sits at stops working when the laptop sleeps;
  # the laptop's client asks the server of the cluster for the link instead.
  @mc
  Scenario: A client connected to one member gets a pairing link for another
    Given a client that manages access is connected to the first member
    And Tailscale names the second member's machine "garden-box.tail5e3a.ts.net"
    When it asks the second member for a pairing link over Tailscale
    Then Tailscale serves the second member over HTTPS at "garden-box.tail5e3a.ts.net"
    And the link comes with the second member's tailnet address
    And the link pairs a device with the second member, not the first

  @mc
  Scenario: A request for an offline member fails without closing the socket
    Given the second member is offline
    When a client asks for something only the second member can serve
    Then that request fails saying the MC is unavailable
    And the socket stays up

  @mc
  Scenario: An upload is forwarded to the MC that issued its link
    Given an upload link issued by the second member
    When a client uploads to the first member with that link
    Then the first member forwards the upload to the second

  @mc
  Scenario: An upload for a member that left fails
    Given an upload link issued by a member that is no longer connected
    When a client uploads with it
    Then the upload fails as a bad gateway

  @mc
  Scenario: A device on another member streams through the connected MC
    Given a simulator running on the second member
    When a client connected to the first member watches it
    Then the first member relays the stream from the second

  @tui
  Scenario: Settings show this machine's cluster
    Given this machine is clustered with "studio", which is connected, and "laptop", which is offline
    When the user opens settings in the terminal client
    Then the cluster group lists "studio" as connected and "laptop" as offline

  @tui
  Scenario: A user invites a machine from the terminal
    When the user picks "Invite a machine to this cluster" in the command palette
    Then the MC is asked for a cluster invite
    And the invite link is copied
    And settings show the invite link

  @tui
  Scenario: An invite only this machine can open says so
    Given the MC listens only on loopback
    When the user picks "Invite a machine to this cluster" in the command palette
    Then the user is warned that only this machine can open the invite

  @tui
  Scenario: A user joins this machine to another's cluster with an invite
    When the user picks "Join another machine's cluster…" in the command palette
    And the user pastes the invite "http://studio:3773/pair#token=abc" and presses Enter
    Then the MC is asked to join with "http://studio:3773/pair#token=abc"
    And the status line says "Joined the cluster."
    And settings list "studio" as connected

  @tui
  Scenario: A join the MC refuses says why
    Given the MC refuses joins saying "The pairing link cannot add machines to a cluster; make a cluster invite instead."
    When the user picks "Join another machine's cluster…" in the command palette
    And the user pastes the invite "http://studio:3773/pair#token=abc" and presses Enter
    Then the status line says "Join failed: The pairing link cannot add machines to a cluster; make a cluster invite instead."

  @tui
  Scenario: Esc leaves the join prompt without joining
    When the user picks "Join another machine's cluster…" in the command palette
    And the user presses "Esc"
    Then the prompt has the keys again
    And the MC was not asked to join

  @tui
  Scenario: A user removes a member from the terminal
    Given this machine is clustered with "laptop", which is connected
    When the user picks "Remove laptop from the cluster" in the command palette
    Then the MC is asked to remove "env-laptop"
    And the status line says "Removed laptop from the cluster."

  @tui
  Scenario: A user sends this machine's version to the other machines from the terminal
    Given this machine runs "1.4.0" and is clustered with "studio", which is connected on "1.3.0"
    When the user picks "Send this version to the other machines" in the command palette
    Then the MC is asked to update the other machines
    And the status line says "studio updated to 1.4.0."

  @tui
  Scenario: A machine that cannot take the version says why in the terminal
    Given this machine runs "1.4.0" and is clustered with "studio", which is connected on "1.3.0" and cannot update saying "This MC cannot update itself."
    When the user picks "Send this version to the other machines" in the command palette
    Then the status line says "studio could not update: This MC cannot update itself."

  @tui
  Scenario: A cluster read that lands after a removal does not bring the member back in the terminal
    Given this machine is clustered with "laptop", which is connected
    And the terminal has read the cluster
    And the MC is slow to read its cluster
    When the user picks "Remove laptop from the cluster" in the command palette
    And the MC answers
    Then the terminal's cluster no longer lists "laptop"

  # The MC says on the sidebar's stream when a machine comes or goes, so the terminal reads
  # the cluster again then, not only when it reconnects or settings open.
  @tui
  Scenario: A machine that joins while the terminal is open is followed without asking
    Given this machine is clustered with "laptop", which is connected
    And the terminal has read the cluster
    When "studio" joins the cluster
    Then the terminal's cluster lists "studio" as connected

  # A project's id is its machine's own: machines set up from one copy of the data share them.
  @tui
  Scenario: Projects that share an id on two machines stay separate in the terminal
    Given this machine and "studio" of its cluster each have a project with the id "p1"
    When the terminal follows the cluster's projects
    Then the project is listed once for each machine
    And a thread started in the project on "studio" is started on "studio"
    And a thread started in the project on "This machine" is started on "This machine"

  # A thread keeps its id on every machine, so the terminal opens one that lives on another
  # machine from its one list, as the desktop's shared sidebar does, and reads it from there.
  @tui
  Scenario: A thread on another machine opens from the terminal's list
    Given "studio" of this machine's cluster has the thread "Beta"
    When the terminal follows the cluster's projects
    And the user opens the thread "Beta" from the terminal's list
    Then the terminal reads that thread from "studio" and not from this machine

  # A project's id, and the path of its checkout, are its machine's own, and machines set up from
  # one copy of the data share them: this machine would act on a project of its own.
  @tui
  Scenario: A project on another machine is renamed there from the terminal
    Given this machine has the project "site" and "studio" of its cluster the project "shop", both with the id "p1"
    When the user renames "shop" to "Atlas" in the terminal
    Then "studio" has the project "Atlas" and this machine still has "site"

  @tui
  Scenario: A project on another machine is removed there from the terminal
    Given this machine has the project "site" and "studio" of its cluster the project "shop", both with the id "p1"
    When the user removes "shop" in the terminal
    Then "studio" has no projects and this machine still has "site"

  @tui
  Scenario: A pull request of a project on another machine is read and closed there from the terminal
    Given this machine has the project "site" and "studio" of its cluster the project "shop", both with the id "p1"
    And the pull request 42 of "shop" is open
    When the user closes the pull request 42 of "shop" in the terminal
    Then "studio" is asked to list, read and close it as its project "p1"
    And this machine is asked about no pull request

  @tui
  Scenario: The terminal says when a project's machine left the cluster before it was asked
    Given this machine has the project "site" and "studio" of its cluster the project "shop", both with the id "p1"
    And the user is asked in the terminal whether to remove "shop"
    When "studio" leaves the cluster and the user confirms
    Then the terminal says "studio" cannot be reached
    And this machine still has "site"

  # The questions name the accounts of the machine that was asked: another one at the same path
  # has its own checkout and its own accounts.
  @tui
  Scenario: Publishing from the terminal does not pass to another machine with the same path
    Given this machine has the project "site" and "studio" of its cluster the project "shop", both at "/srv/work"
    And the user is asked in the terminal how to publish "shop"
    When "studio" leaves the cluster and the user answers
    Then the terminal says publishing failed because "studio" cannot be reached
    And this machine publishes nothing

  @tui
  Scenario: A search match from another machine does not open this machine's file at the same path
    Given this machine has the project "site" and "studio" of its cluster the project "shop", both at "/srv/work"
    And the user searched the contents of "shop" in the terminal
    When the user moves to the thread of "site" and opens the match
    Then the terminal says to open a thread of the searched project
    And no file is read

  # The terminal follows each connected machine with a client of its own, so the rows of a
  # machine it has not reached since it started are missing, and those of one that went
  # offline since are listed as if it were there. The MC's sidebar carries both (shell.ex).
  @backlog @tui
  Scenario: Threads on an offline machine are listed as unavailable in the terminal
    Given this machine is clustered with "laptop", which is offline
    When the terminal starts
    Then the threads on "laptop" are listed as unavailable
    And actions that need "laptop" are unavailable

  @desktop
  Scenario: The desktop's settings show this machine's cluster
    Given this machine is clustered with "studio", which is connected, and "laptop", which is offline
    And the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    Then the MC is asked for its cluster status
    And the cluster page lists "studio" as connected and "laptop" as offline

  @desktop
  Scenario: A user invites a machine from the desktop
    Given the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the user makes a cluster invite
    Then the MC is asked for a cluster invite
    And the invite link is copied
    And the cluster page shows the invite link

  @desktop
  Scenario: The desktop says when only this machine can open an invite
    Given the MC listens only on loopback
    And the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the user makes a cluster invite
    Then the user is warned that only this machine can open the invite

  @desktop
  Scenario: A user joins the desktop's machine to another's cluster with an invite
    Given the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the user joins with "http://studio:3773/pair#token=abc"
    Then the MC is asked to join with "http://studio:3773/pair#token=abc"
    And the cluster page says "Joined the cluster."
    And the cluster page lists "studio" as connected

  @desktop
  Scenario: A join the MC refuses says why on the desktop
    Given the MC refuses joins saying "The pairing link cannot add machines to a cluster; make a cluster invite instead."
    And the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the user joins with "http://studio:3773/pair#token=abc"
    Then the cluster page says "Join failed: The pairing link cannot add machines to a cluster; make a cluster invite instead."

  @desktop
  Scenario: A user removes a member from the desktop
    Given this machine is clustered with "laptop", which is connected
    And the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the user removes "laptop" from the cluster
    Then the MC is asked to remove "env-laptop"
    And the cluster page says "Removed laptop from the cluster."

  @desktop
  Scenario: A user sends this machine's version to the other machines from the desktop
    Given this machine runs "1.4.0" and is clustered with "studio", which is connected on "1.3.0"
    And the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the user sends this machine's version to the other machines
    Then the MC is asked to update the other machines
    And the cluster page says "studio updated to 1.4.0."

  @desktop
  Scenario: A machine that cannot take the version says why on the desktop
    Given this machine runs "1.4.0" and is clustered with "studio", which is connected on "1.3.0" and cannot update saying "This MC cannot update itself."
    And the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the user sends this machine's version to the other machines
    Then the cluster page says "studio could not update: This MC cannot update itself."

  @desktop
  Scenario: A cluster read that lands after a removal does not bring the member back
    Given this machine is clustered with "laptop", which is connected
    And the desktop shell is connected to its MC
    And the MC is slow to read its cluster
    When the user opens Cluster in the desktop's settings
    And the user removes "laptop" from the cluster
    And the MC answers
    Then the cluster page does not list "laptop"

  @desktop
  Scenario: A cluster the MC can no longer read is not shown as it was
    Given this machine is clustered with "laptop", which is connected
    And the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the MC can no longer read its cluster, saying "The MC is shutting down."
    And the user goes back from settings
    And the user opens Cluster in the desktop's settings
    Then the cluster page shows the error "The MC is shutting down." instead of the machines

  # A member the shell's own MC lists can be saved as an environment of its own too,
  # and whichever of the two connections spoke for it last holds its rows (#1756).
  # Removing the saved environment leaves the member to the shell's own MC, its rows
  # and the version they are at with it.
  @desktop @mobile
  Scenario: Removing a saved environment keeps a cluster member the shell's own MC still lists
    Given the app's MC lists the cluster member "Studio" with two threads
    And "Studio" is also saved as an environment of its own, which spoke for it last
    And the user has Studio's thread "t-plans" open
    When the user removes the saved environment "Studio"
    Then both of Studio's threads are still listed
    And the open thread "t-plans" is followed through the app's MC
    When a message arrives on the open thread "t-plans" through the app's MC
    Then the open timeline shows the message
    When one of Studio's threads changes through the app's MC
    Then both of Studio's threads are still listed

  @desktop
  Scenario: A session without administrative access sees the cluster read-only
    Given the desktop shell is connected to its MC
    And the MC can no longer read its cluster, saying "access:read is required"
    When the user opens Cluster in the desktop's settings
    Then the cluster page says the session needs administrative access, with nothing to invite or join

  @desktop
  Scenario: Back leaves the desktop's cluster page
    Given the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the user goes back from settings
    Then the cluster page closes

  @desktop
  Scenario: Another settings section takes the cluster page's place
    Given the desktop shell is connected to its MC
    When the user opens Cluster in the desktop's settings
    And the user picks the settings section "/settings/general"
    Then the cluster page closes
    And the window shows the settings section "/settings/general"

  @shared @backlog-mobile
  Scenario: A member that joins later appears in the client without pairing again
    Given a client paired with a cluster of two machines
    When a third machine joins the cluster
    Then the client lists the third machine's environment within a minute
    And reaches it with the same credential

  @shared @backlog-mobile
  Scenario: A member that left stays until the user removes it
    Given a client lists a machine that has left the cluster
    Then the machine stays listed
    And the user can remove it like any environment

  # The desktop is paired with one MC, its own, so it has no second machine to hand an
  # invite to. A machine joins from its own Cluster page with an invite made on another
  # (the scenarios above), which needs no command line either.
  @dropped @desktop
  Scenario: A user adds a machine to the cluster from settings
    Given the app is paired with two machines that are not clustered
    When the user adds one to the other's cluster from settings
    Then the app asks the first for a pairing link that grants access and gives it to the second
    And the two machines join without the command line

  # Not built. Members on different versions stay connected, but each is still updated on
  # the machine itself or by a client paired with it.
  @backlog @mc
  Scenario: Updating one member of a cluster updates the others
    Given a cluster of two members
    When the user updates the first to a new version
    Then the second moves to that version too
    And the two are connected on it

  @backlog @mc
  Scenario: A member that was away while the cluster moved to a new version is updated from another member
    Given a cluster of two members
    And the second was offline while the first moved to a new version
    When the second comes back
    Then the first gives it the new version over the cluster
    And the second moves to it and connects without anyone pairing with it

  @shared @backlog-desktop @backlog-mobile
  Scenario: A member on another version says so where the cluster is listed
    Given the cluster lists a connected member that runs another HAL-C2 version
    When the user looks at the cluster in settings
    Then the member shows as connected with the version it runs
    And the user is told the two run different versions

  # The inviter signs a challenge with the certificate the invite pins. The joiner
  # answers only after checking it, then encrypts its certificate and entry to that key.
  # A one-time HMAC proves the invite without sending its secret, so these guarantees do
  # not depend on whether the link itself uses HTTP, HTTPS or a tailnet.
  @mc
  Scenario: A join proves it holds the invite without sending the invite's secret
    Given a cluster invite from the first of two MCs that are not clustered
    When the second joins with it over a network someone else can read
    Then the invite's secret never crosses the network
    And the first admits the second because its request was made with that secret

  @mc
  Scenario: Someone who changes a join on the way cannot put their own machine in its place
    Given a cluster invite from the first of two MCs that are not clustered
    When the second joins with it and someone on the network swaps in their own certificate
    Then the first refuses the request because it no longer matches the invite's secret
    And the first admits nobody

  @mc
  Scenario: The inviter proves who it is before the joining machine describes itself
    Given a cluster invite from the first of two MCs that are not clustered
    When the second joins with it
    Then the second talks only to a machine holding the certificate the invite names
    And a machine answering in the first's place learns nothing about the second

  @backlog @mc @priority-low
  Scenario: Members on one network find each other without being told where
    Given a cluster of two members on one LAN whose addresses changed
    When both are online
    Then each finds the other by announcing itself on the LAN

  # The settings that say how the person works are the same on every member: runtime
  # and worktree defaults, how responses stream, sidebar settling, limited threads, the
  # writing style and merge method, price overrides, and the keybindings. Settings that
  # name this machine's paths, binaries, provider instances, projects, devices or
  # secrets, and plugin settings, stay on their MC. Each shared change is stamped, and
  # members keep the newest per setting, whatever order they hear of them in.
  Rule: Settings that belong to the person follow them to every member

    @mc
    Scenario: A shared setting changed on one member reaches the others
      Given a cluster of three members
      When the user sets the default runtime mode to "full-access" on the first
      Then every member's default runtime mode is "full-access"

    @mc
    Scenario: A shared setting reset on one member is reset on the others
      Given a cluster of two members
      And the user sets the default runtime mode to "full-access" on the first
      And every member's default runtime mode is "full-access"
      When the user resets the default runtime mode on the second
      Then no member has a default runtime mode

    @mc
    Scenario: Keybindings follow the person to every member
      Given a cluster of two members
      When the user binds "mod+shift+k" to the command palette on the second
      Then the first has the same keybindings as the second

    @mc
    Scenario: A setting changed while a member was offline reaches it when it is back
      Given a cluster of two members
      And the second is offline
      When the user sets the default runtime mode to "full-access" on the first
      And the second starts again
      Then the second's default runtime mode is "full-access"

    # Settings edited while an MC is down (by hand, or by an MC from before shared
    # settings) count from when the file changed.
    @mc
    Scenario Outline: Changes made apart converge on the newer one
      Given a cluster of two members
      And the second is offline
      When the user sets the default runtime mode to "full-access" on the first
      And the second's settings file is edited to "approval-required" <when> that
      And the second starts again
      Then every member's default runtime mode is "<newer>"

      Examples:
        | when           | newer             |
        | an hour after  | approval-required |
        | an hour before | full-access       |

    @mc
    Scenario: Settings of a machine stay on it
      Given a cluster of two members
      When the user sets the environment icon, a provider's binary path and the default runtime mode to "full-access" on the first
      Then the second's default runtime mode is "full-access"
      And the second has neither the first's environment icon nor its provider settings

    @mc
    Scenario: Secrets never cross to another member
      Given a cluster of two members
      When the user saves a provider API key and a usage limit source's management key on the first, with the default runtime mode "full-access"
      Then the second's default runtime mode is "full-access"
      And neither key is in what the first shares or anywhere in the second's files

    @mc
    Scenario: A removed member no longer shares settings
      Given a cluster of three members
      And the user removes the third member on the first
      And no member admits the third any more
      When the user sets the default runtime mode to "approval-required" on the third
      And the user sets the default runtime mode to "full-access" on the first
      Then the second's default runtime mode is "full-access"
      And the third's default runtime mode is "approval-required"

    @mc
    Scenario: The MC says which settings follow the person
      Given a cluster of two members
      When a client reads the first's settings
      Then it is told which settings are shared with the other members, keybindings among them
      And none of them is one whose secrets the MC keeps apart

    @shared @backlog-desktop @backlog-mobile @backlog-tui @priority-low
    Scenario: Settings that follow the person are marked in settings
      Given a client connected to a member of a cluster
      When the user opens settings
      Then each setting shared with the other members says so
      And the settings of this machine do not
