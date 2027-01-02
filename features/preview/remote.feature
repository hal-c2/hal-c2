# Sources:
#   https://github.com/pingdotgg/t3code/pull/39035
#   https://github.com/pingdotgg/t3code/pull/39415
#   https://github.com/pingdotgg/t3code/pull/39393
#   https://github.com/pingdotgg/t3code/pull/39497
#   https://github.com/pingdotgg/t3code/pull/38045
#   https://github.com/pingdotgg/t3code/pull/37948
#   https://github.com/pingdotgg/t3code/pull/37947
#   https://github.com/pingdotgg/t3code/pull/17316
#   https://github.com/pingdotgg/t3code/pull/26267
#   apps/server-ex/lib/hal_c2/web/protocol.ex (preview, previewAutomation and localServers shapes; unknown MC)
#   apps/server-ex/lib/hal_c2/web/socket.ex (cross-MC subscriptions, remote/4 errors, unsubscribe on close)
#   apps/server-ex/lib/hal_c2/preview.ex (serverEpoch per MC run, watcher monitoring)
#   apps/server-ex/lib/hal_c2/preview_automation.ex (host stream ends on eviction, dropped on socket exit;
#     offered again once a lost MC is back)
#   apps/server-ex/lib/hal_c2/local_servers.ex
#   apps/server-ex/lib/hal_c2/preview_forward.ex, preview_forward/ (preview.forward: listener, grant, pipes)
#   apps/server-ex/lib/hal_c2/cluster/distribution.ex (the cluster link a forward rides on)
#   apps/desktop-qt/src/native/ThreadPreviews.cpp (openAddress: a loopback page of another MC's thread opens through its forward)
#   apps/desktop-qt/src/native/RightPanelController.cpp (thread.openAddress, link.menu's Open link)
#   apps/web/src/components/preview/usePreviewSession.ts, useDiscoveredLocalServers.ts
#   apps/desktop-qt/parity/features.backlog.test.ts (in-app-preview)
#   apps/desktop-qt/src/native/ThreadPreviews.cpp, apps/desktop-qt/src/ShellBridge.cpp (tabs open in the system browser)
#   packages/qml/HalC2/Bricks/ThreadView.qml (web links in a reply)
#   apps/web/src/browser/browserTargetResolver.ts (upstream rewrote localhost to the environment's host,
#     on private networks only; a forward replaces that)
#   Cross-domain: connections/ owns pairing and remote access; mc/ owns cluster membership.

Feature: Preview across MCs and devices
  Browser tabs, local server suggestions and agent browser hosts belong to the MC that runs
  the thread. A client connected to any MC of the cluster can reach them.

  @mc
  Scenario: A client follows browser tabs on another MC of the cluster
    Given the client is connected to one MC of a cluster
    And a thread on a second MC has browser tabs
    When the client watches the second MC's browser tabs
    Then it receives the second MC's tab changes as they happen

  @mc
  Scenario: A client reaches tabs on another MC by the MC's name
    Given the client is connected to one MC of a cluster
    When the client opens a browser tab for a thread on the second MC
    Then the tab is kept by the second MC

  @mc
  Scenario: Local servers are suggested from the machine of the chosen MC
    Given the client is connected to one MC of a cluster
    And a dev server is running on the second MC's machine
    When the client watches the second MC's local servers
    Then the second MC's dev server is suggested
    And servers on the first MC's machine are not

  @mc
  Scenario Outline: Watching preview activity on an MC the server does not know is refused
    When the client watches <activity> on an MC the server does not know
    Then the request fails with "unknown MC"

    Examples:
      | activity           |
      | browser tabs       |
      | local servers      |
      | agent browser work |

  @mc
  Scenario: Watching an MC that has gone away fails with the reason
    Given an MC of the cluster has stopped answering
    When the client watches that MC's browser tabs
    Then the request fails saying the MC is unavailable

  @mc
  Scenario: A desktop hosts the agent's browser for a thread on another MC
    Given the desktop is connected to one MC of a cluster
    And an agent runs in a thread on the second MC
    When the desktop offers its browser to the second MC
    Then the agent's browser actions reach the desktop

  # HAL-C2 #1760: the second MC dropped the browser as they parted, and the desktop was not told.
  @mc
  Scenario: An agent uses the desktop's browser again after the MCs lose touch
    Given the desktop is connected to one MC of a cluster
    And an agent runs in a thread on the second MC
    And the desktop offers its browser to the second MC
    When the MCs lose touch and find each other again
    Then the agent's browser actions reach the desktop

  @mc
  Scenario: A desktop that loses its connection stops receiving agent actions
    Given a desktop is offering its browser to an MC
    When the desktop's connection to the server closes
    Then the MC stops sending it the agent's browser actions
    And any action it had not answered fails as disconnected

  @mc
  Scenario: A client that stops watching no longer gets tab changes
    Given a client is watching an MC's browser tabs
    When the client stops watching
    Then the MC stops sending it tab changes

  @desktop
  Scenario: A client drops its old tabs after the MC restarts
    Given the client shows a thread's browser tabs
    When the MC restarts and a tab change arrives with a new run number
    Then the client lists the thread's tabs again
    And it shows only the tabs the restarted MC has

  @desktop
  Scenario: A late tab list from before a change is ignored
    Given the client has seen a tab change with a newer change number
    When an older tab list arrives
    Then the client keeps the newer tab state

  @desktop
  Scenario: A remote client suggests the MC's dev servers, not its own
    Given the desktop is connected to an MC on another machine
    When the user opens a new browser tab
    Then the suggestions are the dev servers running on the MC's machine

  # Upstream #26267: a server's row cut off where it came from, and hovering hid it behind Stop.
  @backlog @desktop @priority-low
  Scenario: A running dev server's row says where it came from
    Given a dev server a thread's terminal started listens on port 47123
    When the user looks at the running servers
    Then its row shows "localhost:47123" and, below it, the terminal and process that run it
    And pointing at the row leaves that text in view beside Stop

  # Upstream #39393: a modified click on a server of another machine forwards its port and opens the forwarded address.
  # Upstream #26267: as with pull request links, a modified or middle click opens the system browser.
  @backlog @desktop
  Scenario Outline: A dev server can be opened in the system browser
    Given a dev server on the MC's machine listens on port 47123
    When the user <clicks> its row in the running servers
    Then <result>

    Examples:
      | clicks                          | result                                                         |
      | clicks                          | a browser tab opens on it in the panel                         |
      | mod-clicks                      | the system browser opens it at an address this client can reach |
      | middle-clicks                   | the system browser opens it at an address this client can reach |

  # Upstream #38045: the phone opens the page on the phone, over the connection it already has.
  # Upstream #37948: the desktop opens another machine's localhost at its own address, never one of its own servers.
  # Upstream #37947: the environment carries each connection over the client's own connection to it, on every connection mode.
  @backlog @mc @desktop @mobile @priority-low
  Scenario: A client with no MC of its own forwards a dev server's port itself
    Given the client is connected to an MC on another machine and its own machine runs no MC
    And a dev server on that machine listens on port 3000 for that machine only
    When the user opens a browser tab at "http://localhost:3000" for a thread on that MC
    Then the client listens on its own machine and carries the page over its connection to the MC

  # Upstream #37947: a forwarded connection stayed open only as long as its session may use the machine.
  @backlog @mc @desktop @mobile @priority-high
  Scenario: A client's forward closes when its access is revoked
    Given a client carries a dev server's page from an MC on another machine over its own connection
    When an administrator revokes that client's session
    Then the page's open connections to the dev server close
    And no new ones are made
    But renewing the session leaves them open

  # Upstream #38045: on the phone a dev server's page was only a picture of the host's browser.
  @backlog @mobile
  Scenario Outline: The user opens a dev server's page on the phone itself
    Given the phone is connected to "cups", where a dev server listens on port 5173 for that machine only
    When the user opens the page on this device from <place>
    Then the phone shows the page with "localhost:5173" as its address
    And the page reloads as the dev server's files change

    Examples:
      | place                                      |
      | the menu of the thread's browser tab       |
      | a long press on the link in a reply        |

  # Upstream #37947: the environment marks a refused port, so a proxy's failure is not mistaken for it.
  # Upstream #38045: a port nothing listens on is told apart from a machine out of reach.
  @backlog @mc @desktop @mobile
  Scenario Outline: A forwarded page that cannot load says what is in the way
    Given a client opens "http://localhost:5199" for a thread on "cups"
    And <situation>
    Then the page says "<message>"
    And nothing on the user's own machine is opened in its place

    Examples:
      | situation                                | message                                         |
      | "cups" cannot be reached                 | Not connected to cups                           |
      | nothing listens on port 5199 on "cups"   | Nothing is listening on port 5199 on cups       |

  # Upstream #39035: the phone said it was not connected when the server was only too old to forward the page.
  @backlog @mobile @priority-low
  Scenario: A dev server page on an MC too old to forward it asks for an update
    Given the phone is connected to "Build box", whose version cannot forward a dev server
    When the user opens a dev server of "Build box" on the phone
    Then the page says to update HAL-C2 on "Build box"
    And it does not say that the phone is disconnected or that nothing listens on the port

  # Upstream #39415: the phone kept offering pages of a machine whose owner had turned this off.
  @backlog @mobile @priority-low
  Scenario: The phone does not offer local pages of a machine that does not allow them
    Given reaching local servers from other machines is turned off on "Build box"
    When the user looks at a dev server of "Build box" on the phone
    Then the phone does not offer to open its page on this device

  # Until then a forward through an MC on another machine would listen on that machine.
  @desktop
  Scenario: A desktop whose MC is on another machine opens a dev server's address as it is
    Given the desktop's MC runs on another machine and is in a cluster with a second MC
    And a thread on the second MC has a browser tab at "http://localhost:3000"
    When the user opens the tab
    Then the system browser opens "http://localhost:3000"
    And nothing is forwarded

  # Upstream #17316 runs a remote environment's tabs on the user's computer and offers to move a
  # tab into the environment's own browser and back. Only the desktop draws pages here, and
  # the MC has no browser of its own, so there is nowhere to move a tab to; a dev server on the
  # other machine is reached through the MC's forward instead.
  @dropped @desktop
  Scenario: An unreachable page offers to open the tab in the environment's browser
    Given a browser tab for a thread on another machine cannot reach "http://localhost:3000"
    When the user chooses "Open in the environment's browser"
    Then the tab reopens in that environment's browser with the same address, size and profile

  # Upstream #39497: a page could get a PDF of any host loaded in the user's own browser.
  # Dropped: the MC has no browser of its own; the desktop draws every page and its PDFs itself.
  @dropped @desktop
  Scenario: A PDF in the environment's browser is shown only from that environment
    Given a browser tab runs in the environment's own browser
    When its page goes to a PDF on an unrelated host
    Then the PDF is not loaded outside that browser
    But a PDF the environment itself serves is shown

  # A dev server on the thread's machine is usually reachable only from that machine, and
  # its pages, cookies and sign-in callbacks expect the address "localhost". The MC on the
  # user's machine forwards the port over the cluster, so the user's browser opens the same
  # "http://localhost:3000" it would if the dev server ran on this machine.
  Rule: A browser on the client's machine reaches dev servers on the thread's machine

    Background:
      Given the client is connected to the MC on its own machine
      And that MC is in a cluster with a second MC on another machine
      And a dev server on the second MC's machine listens on port 3000 for that machine only

    @mc
    Scenario: Opening a tab for a dev server on another MC forwards its port
      When the client opens a browser tab at "http://localhost:3000" for a thread on the second MC
      Then the client's MC listens on port 3000 for its own machine only
      And a page asked of that port is answered by the second MC's dev server

    @mc
    Scenario: A forwarded dev server keeps its live connections
      Given the client's MC forwards port 3000 for a thread on the second MC
      When a page from the forward opens a websocket to the dev server
      Then messages pass both ways until either side closes it

    @mc
    Scenario: A port already in use on the client's machine is forwarded on another one
      Given port 3000 is in use on the client's machine
      When the client opens a browser tab at "http://localhost:3000" for a thread on the second MC
      Then the client's MC forwards the dev server on a free port of its own machine
      And the client is told the address it forwards to

    @mc
    Scenario Outline: Only a dev server a thread has a tab for is forwarded
      When the client asks to forward <port> of the second MC's machine for a thread
      Then the request is refused
      And nothing listens for it on the client's machine

      Examples:
        | port                                               |
        | a port none of the thread's tabs names             |
        | the second MC's own port, even when a tab names it |
        | the cluster's port, even when a tab names it       |

    @mc
    Scenario: A forward closes with the last tab that uses it
      Given the client's MC forwards port 3000 for a thread on the second MC
      When the thread's last tab at port 3000 is closed
      Then the client's MC stops listening on port 3000

    @mc
    Scenario: A forward to an MC that stops answering closes
      Given the client's MC forwards port 3000 for a thread on the second MC
      When the second MC stops answering
      Then the client's MC stops listening on port 3000
      And connections through it are closed rather than left hanging

    # Else the forward holds the connection for as long as the page keeps it open, and a
    # dev server that stops reading does the same.
    @mc
    Scenario: A connection whose page stops reading closes
      Given the client's MC forwards port 3000 for a thread on the second MC
      When a page from the forward writes to a websocket of the dev server and stops reading
      Then the client's MC closes the page's connection once the page has read nothing for a while
      And the dev server's websocket closes with it

    @mc
    Scenario: A dev server on the client's own MC is not forwarded
      When the client opens a browser tab at "http://localhost:3000" for a thread on its own MC
      Then nothing is forwarded
      And the tab's address stays "http://localhost:3000"

    @desktop
    Scenario: The desktop opens a dev server on another machine through the forward
      Given a thread on the second MC has a browser tab at "http://localhost:3000"
      When the user opens the tab
      Then the system browser opens the address the desktop's MC forwards to the dev server

    # The second MC forwards only a port one of the thread's tabs names.
    @desktop
    Scenario: A dev server link in a reply opens through the forward
      Given the agent of a thread on the second MC writes "http://localhost:3000/cart"
      When the user opens the link
      Then the thread gets a browser tab at "http://localhost:3000/cart"
      And the system browser opens "/cart" on the address the desktop's MC forwards to the dev server

    # Hidden, the desktop no longer follows the thread's tabs, so it asks which there are.
    @desktop
    Scenario: A dev server link opens through the forward after its tab closed elsewhere
      Given a thread on the second MC has a browser tab at "http://localhost:3000"
      And the agent of a thread on the second MC writes "http://localhost:3000/cart"
      And the user hides the thread's previews
      And another client closes the thread's tab at "http://localhost:3000"
      When the user opens the link
      Then the thread gets a browser tab at "http://localhost:3000/cart"
      And the system browser opens "/cart" on the address the desktop's MC forwards to the dev server

    # Upstream #39393: only the app's own browser tabs reached a server on another machine; a database
    # client or curl could not. This relaxes one row of the passing "Only a dev server a thread has a tab for
    # is forwarded": a port no tab names is still refused to a page or an agent, and forwarded when the user
    # asks for it by hand. Its other two rows, the MC's and the cluster's own ports, hold for both.
    @backlog @mc @desktop
    Scenario Outline: The user forwards a port of the thread's machine to this one
      When the user asks to forward <port> of the second MC's machine from <place>
      Then any program on this machine reaches that server at the same port of "localhost"
      And the forward shows which port it has here, a free one where the same port is taken
      And nothing outside this machine can use it

      Examples:
        | port                       | place                            |
        | the listed dev server 3000 | the thread's list of servers     |
        | port 5432, typed by number | the command palette              |

    # The boundary of #39393 on HAL-C2: a second MC's port would hand out its API and the cluster's would
    # hand out the cluster, whoever asks.
    @backlog @mc @priority-high
    Scenario Outline: A port that belongs to HAL-C2 is never forwarded by hand
      When the user asks to forward <port> of the second MC's machine, typed by number
      Then the request is refused, saying the port belongs to HAL-C2
      And nothing listens for it on this machine

      Examples:
        | port                     |
        | the second MC's own port |
        | the cluster's port       |

    # Upstream #39393: a forward reaches whatever listens on the machine, so it takes the access a terminal takes.
    @backlog @mc @priority-high
    Scenario Outline: Forwarding by hand takes terminal access to the machine
      Given a client that may read threads on the second MC but not use its terminals
      When it asks to <request>
      Then the request is refused and no forward is opened or closed

      Examples:
        | request                                        |
        | forward port 5432 of the second MC's machine   |
        | stop a forward of that machine's port          |

    # Upstream #39393: a forward made by hand holds a port here until it is stopped.
    @backlog @mc @desktop
    Scenario: The user sees and stops the ports they forwarded
      Given the user forwarded port 3000 of the second MC's machine
      When the user lists the forwarded ports
      Then port 3000 is listed with its machine, and can be opened in the browser, copied or stopped
      When the user stops it
      Then this machine no longer listens on it and its open connections are closed
      And quitting the app stops every forward the user made

    # Upstream #39415: anyone who could operate a terminal reached every local port of the host, and its
    # owner could not turn that off.
    @backlog @mc @desktop
    Scenario: A machine's owner stops other machines from reaching its local servers
      Given the client's MC forwards port 3000 for a thread on the second MC
      When the user turns off reaching local servers from other machines on the second MC
      Then the forward's open connections close at once and new ones are refused
      And clients no longer offer to forward a port of that machine or to open its local pages
      When the user turns it on again
      Then port 3000 can be forwarded again
      But a client that may not change who has access to the second MC cannot turn it on or off
