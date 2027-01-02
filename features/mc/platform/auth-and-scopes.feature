# Sources:
#   https://github.com/pingdotgg/t3code/pull/38991
#   https://github.com/pingdotgg/t3code/pull/38974
#   https://github.com/pingdotgg/t3code/pull/39027
#   https://github.com/pingdotgg/t3code/pull/39495
#   https://github.com/pingdotgg/t3code/pull/37980
#   https://github.com/pingdotgg/t3code/pull/37871
#   https://github.com/pingdotgg/t3code/pull/38037
#   https://github.com/pingdotgg/t3code/pull/35559
#   https://github.com/pingdotgg/t3code/pull/36393
#   https://github.com/pingdotgg/t3code/pull/37042
#   https://github.com/pingdotgg/t3code/pull/27848
#   https://github.com/pingdotgg/t3code/pull/25222
#   https://github.com/pingdotgg/t3code/pull/24554
#   https://github.com/pingdotgg/t3code/pull/19616
#   https://github.com/pingdotgg/t3code/pull/17370
#   https://github.com/pingdotgg/t3code/pull/18509
#   https://github.com/pingdotgg/t3code/pull/14128
#   https://github.com/pingdotgg/t3code/pull/17772
#   https://github.com/pingdotgg/t3code/pull/20432
#   https://github.com/pingdotgg/t3code/pull/10298
#   https://github.com/pingdotgg/t3code/pull/9791
#   https://github.com/pingdotgg/t3code/pull/9790
#   https://github.com/pingdotgg/t3code/pull/9789
#   https://github.com/pingdotgg/t3code/pull/9788
#   https://github.com/pingdotgg/t3code/pull/9787
#   https://github.com/pingdotgg/t3code/pull/9786
#   https://github.com/pingdotgg/t3code/pull/9785
#   apps/server-ex/lib/hal_c2/auth.ex (pairing tokens, sessions, tickets, desktop bootstrap, access stream)
#   apps/server-ex/lib/hal_c2/web/router.ex (/oauth/token, /api/auth/*, with_scope)
#   apps/server-ex/lib/hal_c2/web/socket.ex (authAccess shape, current session)
#   apps/server-ex/lib/hal_c2/rpc.ex (the hal-c2.* socket twins of /api/auth/*)
#   apps/server-ex/lib/hal_c2/web.ex (the MC's access token)
#   apps/server-ex/lib/mix/tasks/hal_c2.pair.ex
#   apps/server-ex/test/hal_c2/scenarios_test.exs (access scenarios)
#   packages/contracts/src/auth.ts, environmentHttp.ts (AuthAccessStreamEvent, scope errors)
#   apps/server/src/auth/SessionStore.ts (WebSocketSessionRevokedError)
#   apps/server/src/auth/EnvironmentAuth.ts (client ordering, DPoP session lifetime, startup link hidden)
#   apps/server/src/auth/PairingGrantStore.ts (token alphabet and length, single use, key-bound grants)
#   apps/server/src/auth/dpop.ts (proof checks and replay)
#   apps/server-ex/lib/hal_c2/auth/exchange_limit.ex (failed exchanges limited per client and per grant)
#   apps/server-ex/lib/hal_c2/auth/dpop.ex (proofs from before a restart refused)
#   apps/server/src/auth/http.ts (credential responses are no-store)
#   apps/server/src/auth/utils.ts (client metadata, per-port cookie name)
#   apps/server/src/cli/auth.ts, apps/server/src/cliAuthFormat.ts (hal-c2 auth pairing and session
#     commands: mint, list, revoke, JSON output, while the server is stopped)
#   apps/server/src/auth/RpcAuthorization.ts (scope each RPC needs)
#   docs/user/remote-access.md (Manage or revoke access)
#   docs/internals/environment-auth.md
#   docs/operations/development.md (Reusable dev credential)
#   AGENTS.md (npx hal-c2 pair, HAL_C2_DEV_AUTH_TOKEN)
#   https://github.com/pingdotgg/t3code/pull/23782
#   https://github.com/pingdotgg/t3code/pull/30337
#   https://github.com/pingdotgg/t3code/pull/35640

Feature: MC authentication and scopes
  An MC issues its own sessions. Pairing hands out a session with a set of scopes, a
  session buys short-lived socket tickets, and administrators see and revoke access.

  Background:
    Given a running MC

  @mc
  Scenario: A pairing token is exchanged for a 30-day session
    Given a pairing token minted on the MC
    When a client exchanges it with its label, device type and OS
    Then the client receives a bearer access token that lasts 30 days
    And the grant lists the scopes it carries

  @mc
  Scenario: A pairing token works once
    Given a pairing token that a client already exchanged
    When another client exchanges it
    Then the exchange fails as an invalid grant

  @mc
  Scenario: A pairing token expires after five minutes
    Given a pairing token minted six minutes ago
    When a client exchanges it
    Then the exchange fails as an invalid grant

  @mc @priority-low
  Scenario: Pairing tokens can be typed by hand
    When the MC mints a pairing token
    Then it is 12 characters long
    And it uses no characters that look alike, such as 0 and O or 1 and I

  @mc
  Scenario: Two clients racing for one pairing token leave exactly one session
    Given a pairing token that has not been exchanged
    When two clients exchange it at the same moment
    Then exactly one of them receives a session
    And the other is refused as an invalid grant

  @mc
  Scenario: A pairing link bound to a client key only pairs that client
    Given a pairing link minted for a client's DPoP key
    When a client that holds another key exchanges it
    Then the exchange is refused as an invalid grant
    And the client that holds the named key can still exchange it

  @mc
  Scenario: A pairing token is minted next to a running MC
    Given the MC is running
    When an operator mints a pairing link from the command line
    Then it prints a link with a one-time token for standard scopes
    And the running MC accepts it

  @mc
  Scenario Outline: Scopes granted by each kind of pairing
    When a client pairs with <credential>
    Then its session carries <scopes>

    Examples:
      | credential                   | scopes                                                                                |
      | a command-line pairing token | orchestration:read, orchestration:operate, terminal:operate, review:write, relay:read |
      | the desktop bootstrap token  | the standard scopes plus access:read, access:write and relay:write                    |
      | a pairing link naming scopes | only the named scopes the MC knows                                                    |

  # Upstream #20432 dropped the standard/administrative split: standard scopes already hold
  # terminal:operate (a shell as the MC's user), from which every scope can be minted, so
  # access and relay management join the default. Blocked on the maintainers deciding to
  # follow it; if they do, the rows above and the scenarios that pair "with standard scopes"
  # to show a refusal pair with an explicitly narrowed grant instead.
  @backlog @blocked @mc
  Scenario: An ordinary pairing grants access and relay management by default
    When a client pairs with a command-line pairing token that names no scopes
    Then its session carries access:read, access:write and relay:write besides the standard scopes
    And a session paired before the change keeps the scopes it was granted

  @mc
  Scenario: The desktop bootstrap token can be exchanged repeatedly for a day
    Given the desktop app started the MC with a bootstrap token
    When its window exchanges the token again an hour later
    Then it receives another administrative session

  @mc
  Scenario: The desktop bootstrap token stops working a day after boot
    Given the MC booted more than 24 hours ago with a bootstrap token
    When the desktop app exchanges that token
    Then the exchange fails as an invalid grant

  @mc
  Scenario: A session buys a single-use socket ticket
    Given a client with a valid session
    When it asks for a socket ticket
    Then it receives a ticket valid for five minutes
    And the long-lived token never appears in the socket URL

  # The MC's access token (<data>/access-token) is readable only by the user the MC
  # runs as, so on HTTP it carries the same trust `?token=` has on the socket.
  @mc
  Scenario: Local tools authenticate over HTTP with the MC's access token
    Given a local tool that read the MC's access token
    When it asks the MC about its session with that token as a bearer
    Then the MC says it is authenticated with the administrative scopes
    And the tool can buy a socket ticket with that token
    And a socket opened with that ticket may do anything the MC's own token may

  @mc
  Scenario: The MC's access token is not a paired client
    Given a local tool bought a socket ticket with the MC's access token
    When an administrator lists the authorized clients
    Then the MC's access token is not among them

  # Upstream #24554: a socket ticket opened any ticket route, and a DPoP session's ticket
  # worked for anyone holding the string.
  @mc @priority-high
  Scenario Outline: A socket ticket opens only the route it was bought for
    Given a client bought a socket ticket for <route>
    When it opens <other> with that ticket
    Then the MC refuses the socket

    Examples:
      | route              | other              |
      | the RPC socket     | a media stream     |
      | media streams      | the RPC socket     |

  # Upstream #24554: a DPoP session's socket ticket needs a fresh proof from the session's key.
  @mc @priority-high
  Scenario Outline: A DPoP session's RPC ticket needs a fresh proof from the session's key
    Given a DPoP client bought an RPC socket ticket
    When the socket is opened with <proof>
    Then the MC <answer>

    Examples:
      | proof                                   | answer           |
      | a fresh proof from the client's key     | opens the socket |
      | no proof                                | refuses it       |
      | a proof from another key                | refuses it       |
      | a proof that was already used           | refuses it       |

  # Upstream #24554: a ticket bought without naming a route keeps opening either socket.
  @mc
  Scenario: A ticket bought without naming a route still opens either
    Given an older client bought a socket ticket without naming a route
    Then it can open the RPC socket or a media stream with it

  @mc
  Scenario: A ticket request without a valid session is refused
    When a client asks for a socket ticket with an unknown bearer token
    Then the MC answers unauthorized

  @mc
  Scenario: A client reads its own session
    Given a client with a valid session
    When it asks the MC about its session
    Then the MC says it is authenticated with its scopes and expiry
    And without a credential the MC says it is not authenticated

  @mc
  Scenario: An expired session is refused
    Given a session that expired
    When the client asks for a socket ticket with it
    Then the MC answers unauthorized

  # Clients renew a session before it runs out, so a saved environment stays signed in.
  @mc
  Scenario: A session can be renewed without closing its sockets
    Given a client whose session runs out in a day, with a socket open
    When it renews its session
    Then its session is valid for 30 days from now, with the same token
    And administrators watching the access list see the new expiry
    And the socket stays open

  @mc
  Scenario: Renewing never shortens a session
    Given a client whose session runs out in a year
    When it renews its session
    Then its session still runs out in a year

  @mc
  Scenario: A session that expired cannot be renewed
    Given a session that expired
    When it renews its session
    Then the MC answers unauthorized

  @mc
  Scenario Outline: Access management needs the right scope
    Given a client whose session lacks <scope>
    When it tries to <action>
    Then the MC refuses saying <scope> is required

    Examples:
      | scope        | action                            |
      | access:write | create a pairing link             |
      | access:read  | list pairing links                |
      | access:write | revoke a pairing link             |
      | access:read  | list authorized clients           |
      | access:write | revoke a client                   |
      | access:write | revoke every other client         |

  # The socket twins of /api/auth/*, for clients that hold a socket and no bearer.
  @mc
  Scenario Outline: Access management over the socket needs the same scope
    Given a device paired with standard scopes
    When it calls <method> on the MC
    Then only that call fails saying <scope> is required
    And the rest of its socket keeps working

    Examples:
      | method                    | scope        |
      | hal-c2.createPairingLink  | access:write |
      | hal-c2.pairingLinks       | access:read  |
      | hal-c2.revokePairingLink  | access:write |
      | hal-c2.clients            | access:read  |
      | hal-c2.revokeClient       | access:write |
      | hal-c2.revokeOtherClients | access:write |

  @mc
  Scenario: An administrator manages pairing links over the socket
    Given an administrator's socket
    When it creates a pairing link labelled "Tablet" through hal-c2.createPairingLink
    Then hal-c2.pairingLinks lists the link without its credential
    When it revokes the link through hal-c2.revokePairingLink
    Then hal-c2.pairingLinks no longer lists it
    And the revoked link no longer pairs

  @mc
  Scenario: An administrator manages paired clients over the socket
    Given an administrator's socket
    And two other paired clients
    Then hal-c2.clients marks the administrator's own session as current
    And hal-c2.revokeClient refuses the administrator's own session
    When it revokes one of the others through hal-c2.revokeClient
    And it revokes every other client through hal-c2.revokeOtherClients
    Then hal-c2.clients lists only the administrator's session

  # A session lives on the MC that paired it; on another member the caller has none, so
  # every session there would count as "other".
  @mc
  Scenario Outline: Paired clients are managed only on the MC the caller's session lives on
    Given an administrator's socket
    And two other paired clients
    And another member of the MC's cluster
    When the administrator calls <method> on that member
    Then the call is refused because the caller's session lives on another MC
    And no client was revoked

    Examples:
      | method                    |
      | hal-c2.clients            |
      | hal-c2.revokeClient       |
      | hal-c2.revokeOtherClients |

  # Upstream #23782: a token sent as "bearer" or "bEaReR" was refused before it was checked.
  @mc
  Scenario Outline: The bearer scheme is read in any letter case
    When a local tool sends the MC's access token with the scheme "<scheme>"
    Then the MC says it is authenticated

    Examples:
      | scheme |
      | Bearer |
      | bearer |
      | bEaReR |

  # Upstream #30337: a DPoP token sent as "dpop" matched neither scheme and was refused as no credential.
  @mc @priority-low
  Scenario Outline: The DPoP scheme is read in any letter case
    Given a client holds a DPoP-bound access token and a fresh proof from its key
    When it sends the token with the scheme "<scheme>"
    Then the MC says it is authenticated
    And a refused request is challenged for DPoP whatever the scheme's case

    Examples:
      | scheme |
      | DPoP   |
      | dpop   |
      | DPOP   |

  # Upstream #23782: refusals say which part was wrong, without repeating the credential.
  @mc @priority-low
  Scenario Outline: A refused MCP request says what was wrong with its credential
    When an agent calls the MCP server with <authorization>
    Then it is refused as <reason>
    And the refusal does not contain the credential

    Examples:
      | authorization                 | reason                      |
      | no Authorization header       | a missing credential        |
      | a Basic credential            | an unsupported scheme       |
      | the scheme "Bearer", no token | an empty credential         |
      | an expired token              | an unknown or expired token |

  @mc
  Scenario: Access requests without a bearer are refused as missing credentials
    When a client calls an access route without a bearer token
    Then the MC answers that a credential is missing

  @mc
  Scenario: A malformed access request is refused
    When an administrator sends an access request with an invalid body
    Then the MC answers that the request is invalid

  @mc
  Scenario: An administrator sees access changes live
    Given an administrator follows the MC's access list
    When a pairing link is created and then revoked
    And another device pairs
    Then each change arrives as it happens
    And the revoked link no longer pairs

  @mc
  Scenario: A standard session cannot follow the access list
    Given a device paired with standard scopes
    When it asks to follow the access list
    Then only that subscription fails saying access:read is required
    And the rest of its socket keeps working

  @mc
  Scenario: The access list marks the viewer's own session
    Given an administrator follows the MC's access list
    Then the administrator's own session is marked as current

  @mc
  Scenario: The access list shows which clients are connected
    Given an administrator follows the MC's access list
    When a paired device opens a socket
    Then that client shows as connected with its last connection time

  @mc
  Scenario: Paired clients are listed administrators first, then connected, then newest
    Given three paired clients, one of them an administrator
    And one of the others has an open socket
    When an administrator lists the authorized clients
    Then the administrator comes first
    And the connected client comes before the one that is not connected
    And clients that tie are listed newest first

  @mc
  Scenario: A client with an open socket stays listed past its expiry
    Given a paired client whose session has expired
    And it still has a socket open
    When an administrator lists the authorized clients
    Then the client is listed as connected
    And once its last socket closes it is no longer listed

  @mc
  Scenario: The MC's own startup link is not listed with pairing links
    Given the MC minted a link for the app that started it
    And an administrator created a pairing link labelled "Tablet"
    When an administrator lists pairing links
    Then only the "Tablet" link is listed

  @mc @priority-low
  Scenario: A client's surface and app version are recorded when it connects
    Given a paired client
    When it opens a socket reporting its surface and app version
    Then the authorized clients list shows that surface and version for it
    And a later connection that reports only a version keeps the surface it reported before

  @mc
  Scenario Outline: A pairing link carries only scopes its creator holds
    Given an administrator creating a pairing link
    When it names <scopes>
    Then the MC <outcome>

    Examples:
      | scopes                                          | outcome                                    |
      | a scope that the administrator does not hold    | refuses the link as an invalid scope       |
      | an unknown scope                                | refuses the link as an invalid scope       |
      | no scopes at all                                | refuses the link as an invalid scope       |
      | the same scope twice                            | refuses the link as an invalid scope       |
      | the default scopes without holding all of them  | refuses the link as an invalid scope       |

  @mc
  Scenario: Responses that carry credentials are never cached
    When a client exchanges a pairing token or asks for a socket ticket
    Then the answer is marked as not storable by browsers or proxies

  @mc
  Scenario Outline: A call is refused when the session lacks the scope that matches what it changes
    Given a client whose session lacks <scope>
    When it <action>
    Then the MC refuses saying <scope> is required

    Examples:
      | scope                  | action                                         |
      | orchestration:operate  | reports the host's power state                 |
      | orchestration:read     | reports that the client is in the foreground   |
      | orchestration:operate  | submits a review on a pull request             |
      | orchestration:read     | previews a pull request                        |
      | review:write           | reads a review diff                            |
      | orchestration:operate  | opens a preview                                |
      | orchestration:read     | lists previews                                 |

  # The MC has no relay client to install or ask about yet, so nothing exercises these two scopes.
  @backlog @mc
  Scenario Outline: A relay call is refused when the session lacks the scope that matches what it changes
    Given a client whose session lacks <scope>
    When it <action>
    Then the MC refuses saying <scope> is required

    Examples:
      | scope       | action                             |
      | relay:write | installs the relay client          |
      | relay:read  | asks for the relay client's status |

  @mc
  Scenario: A client's device type is read from its user agent
    When a phone, a tablet and a desktop browser each pair
    Then the MC records each as mobile, tablet and desktop

  @mc
  Scenario: A client's own device description wins over its user agent
    When a client pairs presenting a device type, an operating system and a label
    Then the MC records what the client presented
    And only what it left out is read from the user agent

  @mc @priority-low
  Scenario: The address a client paired from is recorded without IPv6 wrapping
    When a client pairs from an IPv4 address that the system reports as an IPv4-mapped IPv6 address
    Then the authorized clients list shows the plain IPv4 address

  # Upstream #35559: every device paired over Tailscale Serve was listed as 127.0.0.1.
  @mc @backlog
  Scenario Outline: A client that pairs through a proxy is recorded by <recorded>
    When a client at "100.64.0.2" pairs through a proxy that reaches the MC from <peer>
    Then the authorized clients list shows <recorded>

    Examples:
      | peer                                     | recorded            |
      | this machine, as Tailscale Serve does    | the client's own address |
      | another machine on the network           | the proxy's address |

  @mc
  Scenario: A command-line tool is recorded as a bot
    When curl or wget exchanges a pairing token
    Then the MC records its device type as bot

  # hosted-web-app: only a browser keeps its session in a cookie, and two servers on one host
  # share cookies across ports, so the web app named its cookie after its port.
  @dropped @mc
  Scenario: Servers on one host keep their browser session cookies apart
    Given two MCs on one machine on different ports
    When a browser signs in to both
    Then each MC reads only the session cookie that it set

  # hosted-web-app: upstream #18509 accepts a session cookie only from the server's own page.
  # The MC's clients sign in with bearer credentials and no browser session exists to guard.
  @dropped @mc
  Scenario: A browser session cookie sent from another site's page is refused
    Given a browser holds a session cookie for the MC
    When a page from another origin sends a request with that cookie
    Then the MC refuses the request as an invalid credential

  # Upstream #27848: a valid bearer token wins over a blank session cookie (hosted web app).
  # The MC keeps no browser session cookie, so there is no cookie to be blank.
  @dropped @mc
  Scenario: A blank session cookie does not hide a valid bearer token
    Given a request carries an empty session cookie and a valid bearer token
    When it reaches the MC
    Then the MC authenticates it with the bearer token

  @mc
  Scenario: Listed pairing links never reveal their secret
    Given an administrator created a pairing link
    When anyone lists pairing links
    Then the link is listed with its label, scopes and expiry
    And its credential is not in the listing

  @mc
  Scenario: An administrator cannot revoke the session they are using
    When an administrator revokes their own current session
    Then the MC refuses because the current session cannot be revoked

  @mc
  Scenario: Revoking every other client keeps the caller
    Given three paired clients
    When an administrator revokes every other client
    Then the other two sessions are revoked
    And the MC reports how many it revoked

  # Upstream #39495: pairing codes nobody had used yet still paired after everyone else was revoked.
  @backlog @mc @priority-high
  Scenario: Revoking every other client also revokes the pairing links nobody has used
    Given an administrator created a pairing link labelled "Tablet" and nobody has used it
    When an administrator revokes every other client
    Then the "Tablet" link no longer pairs and is no longer listed
    But a link bound to the administrator's own device key still works

  @mc
  Scenario: Sessions survive an MC restart
    Given a paired client
    When the MC restarts
    Then the client's session still works

  @mc
  Scenario: Auth records from an older MC gain their new fields
    Given an MC store written before client metadata was recorded
    When the MC starts
    Then its pairing and session records gain the missing fields
    And existing sessions keep working

  @mc
  Scenario: Every RPC requires the scope it declares
    Given a device paired without terminal:operate
    When it tries to write to a terminal
    Then the MC refuses saying terminal:operate is required

  @mc
  Scenario: Revoking a client closes the sockets it has open
    Given a paired client has an open socket
    When an administrator revokes that client
    Then the client's socket is closed as revoked
    And it cannot reconnect with its old session

  @mc
  Scenario Outline: A session that ends closes the sockets it has open
    Given a paired client has an open socket
    When <ending>
    Then the client's socket is closed
    And it cannot reconnect with its old session

    Examples:
      | ending                                                      |
      | the client's session expires                                |
      | the client's session is replaced by a new one               |
      | an administrator revokes the client while its socket opens  |

  # Upstream #37871: preview and device streams already open went on after their session had ended.
  @backlog @mc @priority-high
  Scenario Outline: A session that ends stops the pictures it is watching
    Given a paired client is watching <stream> through the MC
    When the client is revoked or its session expires
    Then the stream is closed at once
    And the MC stops reading it from where it came from

    Examples:
      | stream                  |
      | a shared preview tab    |
      | a device's screen       |

  @mc
  Scenario: A client revoked during a long save is shut out before the revoke is saved
    Given a paired client has an open socket
    When an administrator revokes that client during a save that outlasts the wait for it
    Then the administrator is told that the revoke is not saved yet
    And the client's socket is closed as revoked
    And it cannot reconnect with its old session
    And the client is removed once the save ends

  @mc
  Scenario: A pairing refused during a long save leaves its link unused
    Given a pairing link with standard scopes
    And a paired client has an open socket
    When a client exchanges it during a save that outlasts the wait for it
    Then the exchange is refused as busy, to be tried again
    And the paired client can still open a socket
    And the link pairs one client once the save ends

  @mc
  Scenario: A token exchange can narrow the scopes it asks for
    Given a pairing link with administrative scopes
    When a client exchanges it asking only for orchestration:read
    Then its session carries only orchestration:read

  # Upstream #25222: a read-only pairing code refused for full MCP access stays usable for read-only access.
  @mc
  Scenario: A token exchange asking for more than its link grants leaves the link unused
    Given a pairing link with standard scopes
    When a client exchanges it asking for access:write
    Then the exchange is refused as an invalid scope
    And the link still pairs a client that asks for what it grants

  @mc
  Scenario: A client proves possession of its key with DPoP
    Given a client that paired with a DPoP key
    When it presents its access token with a proof
    Then the MC accepts it
    And a token presented with an invalid proof is refused rather than treated as a bearer

  # Upstream #19616: the host computed DPoP key thumbprints with its locale's sort order, so hosts
  # in a Latvian, Lithuanian, Basque or Azerbaijani locale refused valid clients.
  @mc @priority-high
  Scenario: A client's key is recognised whatever the host's locale
    Given the MC runs under a Latvian, Lithuanian, Basque or Azerbaijani locale
    And a client that paired with a DPoP key
    When it presents its access token with a proof
    Then the MC accepts it

  @mc
  Scenario: A session bound to a client key lasts one hour and is not a plain bearer
    Given a client that paired with a DPoP key
    Then its session expires after one hour, not thirty days
    And presenting that token as a plain bearer is refused
    And presenting a token that is not bound to a key under the DPoP scheme is refused

  # Upstream #37980: a directly paired device had to pair again after 30 days. Its token now lasts an hour and is
  # renewed with the device's own key. The MC renews plain sessions already ("A session can be renewed without
  # closing its sockets"), but a key-bound one ends after an hour.
  @backlog @mc
  Scenario: A device paired with its own key renews its session with that key
    Given a client that paired from a pairing link with its own key two hours ago
    When it asks for a new token with a proof from that key
    Then it gets a token for another hour on the same session
    And the session now runs out 30 days from now and is still one row in the access list
    And the sockets it has open stay open

  # Upstream #37980: a copied token is worth nothing without the device's key.
  @backlog @mc @priority-high
  Scenario Outline: A key-bound session is not renewed <when>
    Given a client that paired from a pairing link with its own key
    When a new token is asked for <when>
    Then the MC refuses to renew it

    Examples:
      | when                                         |
      | with a proof from another key                |
      | without a proof                              |
      | after an administrator revoked the session   |
      | after the device was away for 31 days        |

  @mc
  Scenario: A DPoP proof works once
    Given a client that paired with a DPoP key
    And it presented its token with a proof that the MC accepted
    When the same proof is presented again
    Then the MC refuses it as a replay

  @mc
  Scenario Outline: A DPoP proof that does not fit the request is refused for a reason
    Given a client that paired with a DPoP key
    When it presents a proof that <problem>
    Then the MC refuses it as <reason>

    Examples:
      | problem                                          | reason           |
      | was signed too long ago or in the future         | time_window      |
      | was signed by a key other than the paired one    | key_mismatch     |
      | names another method or address than the request | request_mismatch |
      | was made for a different access token            | token_mismatch   |
      | is not a well-formed proof                       | invalid_proof    |

  # A proof the last run accepted is forgotten with its replay table, so a new MC
  # refuses every proof dated before it could have claimed one (#1034).
  @mc
  Scenario: A restarted MC refuses DPoP proofs signed in its first seconds
    Given a client that paired with a DPoP key
    When the MC starts again in a new process
    And it presents its access token with a proof signed as the MC started
    Then the MC refuses it as time_window
    And a proof signed once the MC has been up for five seconds is accepted

  @mc
  Scenario: A client that keeps failing to pair is turned away, but a valid grant still pairs it
    Given a client whose last 20 token exchanges failed
    When it tries to pair with a grant the MC does not know
    Then the MC answers that it is busy and says when to try again
    And a pairing token the MC minted still pairs the client

  @mc
  Scenario: Attempts from many addresses do not give a grant back its spent budget of failed proofs
    Given a client whose last 20 token exchanges failed
    And it sent 10 bad proofs with a pairing token the MC minted
    When attempts from more than a thousand other addresses arrive
    And the client fails 20 more token exchanges
    Then pairing with that token from the client is still turned away until its minute is up

  @mc
  Scenario: A reusable development credential signs in every worktree on one host
    Given a fixed development auth token is configured
    When a browser presents it to a development MC
    Then the MC grants an administrative session
    And revoking it locally does not affect another worktree
    When the development token is rotated
    Then the previous development credential is refused
    And the replacement development credential signs in
    When the development token is removed
    Then the previous development credential is refused

  @mc
  Scenario: A non-development MC removes a reusable development credential
    Given a fixed development auth token is configured
    When a browser presents it to a development MC
    Then the MC grants an administrative session
    When a non-development MC restarts on the same store with that token in its environment
    Then the previous development credential is refused

  @mc
  Scenario: The desktop's new bootstrap session replaces its previous one
    Given the desktop app exchanged its bootstrap token before a restart
    When it exchanges the new token after the restart
    Then the earlier desktop session is revoked in the same step

  @mc
  # The clients to list are paired first; the scenario named none.
  Scenario: A command-line tool lists and revokes access
    Given three paired clients
    When an operator lists sessions from the MC's command line
    Then it sees the same clients as Connections settings
    And it can revoke one of them

  @mc
  Scenario: A pairing link from the command line can carry a lifetime, a label and a public address
    When an operator mints a pairing link with a lifetime of one hour, the label "Ana's phone" and the public address "https://mc.example.com"
    Then the printed link points at "https://mc.example.com" and carries a one-time token
    And the link expires after one hour
    And Connections settings lists the link as "Ana's phone"

  # Upstream #14128: the readable output printed "DateTime.Utc(...)" for the expiry.
  @mc
  Scenario: A minted pairing link's readable output gives its expiry as an ISO 8601 time
    When an operator mints a pairing link from the command line
    Then the output says when the link expires as an ISO 8601 time such as "2026-09-28T00:56:46.668Z"

  @mc
  Scenario: An operator can print a minted pairing link as JSON
    When an operator mints a pairing link from the command line and asks for JSON
    Then the output is only a JSON document with the link's id, label, token, scopes and expiry

  @mc
  Scenario: A session token is issued from the command line for a headless client
    When an operator issues a session for the subject "ci" from the command line
    Then the MC prints a bearer token that signs in as a session for "ci"
    And the session has administrative scopes
    And the session is listed with the other clients and can be revoked

  @mc
  Scenario Outline: A session issued from the command line is printed the way the operator asked
    When an operator issues a session from the command line asking for <form>
    Then the output is <result>

    Examples:
      | form       | result                                                                         |
      | the token  | only the bearer token, so a script can capture it                              |
      | JSON       | only a JSON document with the session id, token, scopes, subject and expiry    |

  @mc
  Scenario: Pairing links listed from the command line show their details but never their secret
    Given two pairing links are waiting to be used
    When an operator lists pairing links from the command line
    Then each link shows its id, label, scopes and expiry
    And no link shows its token
    But the desktop's own bootstrap link is not listed

  @mc
  Scenario: Sessions listed from the command line show how each client is used
    Given a paired client that has never connected to the MC
    When an operator lists sessions from the command line
    Then the client shows its scopes, method, subject, issue time and expiry
    And its last connection reads "never"
    And a session with no client label reads "unlabeled client"
    And bearer tokens are never shown

  @mc
  Scenario Outline: Listing from the command line with nothing active says so
    Given there are no <things>
    When an operator lists <things> from the command line
    Then the output says "<message>"

    Examples:
      | things        | message                          |
      | pairing links | No active pairing credentials.   |
      | sessions      | No active sessions.              |

  @mc
  Scenario Outline: Revoking from the command line says whether anything was revoked
    Given <state>
    When an operator revokes it by id from the command line
    Then the output says <result>

    Examples:
      | state                                     | result                                       |
      | a pairing link waiting to be used         | the pairing credential was revoked           |
      | a pairing link that was already used      | no active pairing credential has that id     |
      | a paired client's session                 | the session was revoked                      |
      | a session that is already revoked         | no active session has that id                |

  # Upstream #38974: a client revoked from the command line kept its open connection until it reconnected.
  @backlog @mc @priority-high
  Scenario: Revoking a client from the command line closes its open connection
    Given a paired client has an open socket to the running MC
    When an operator revokes that client's session from the MC's command line
    Then the client's socket is closed at once

  # Upstream #38974: only a server that is known to be gone lets the command change its data directly.
  @backlog @mc
  Scenario Outline: A revoke from the command line never claims more than it knows
    Given <state>
    When an operator revokes a client's session from the MC's command line
    Then <outcome>

    Examples:
      | state                                              | outcome                                                            |
      | no MC is running                                   | the session is revoked and the command says so                     |
      | an MC is running but cannot be reached             | the command fails and the session is unchanged                     |
      | the running MC takes the request and never answers | the command fails, saying the change may or may not have been made |

  # Upstream #38991: a command that wrote past the running server left open clients with a stale list.
  @backlog @mc @desktop
  Scenario: A pairing link revoked from the command line leaves open Connections settings
    Given the user has Connections settings open with a pairing link listed
    When an operator revokes that pairing link from the MC's command line
    Then the link is gone from the open list without reloading it

  @mc
  Scenario: Access can be managed from the command line while the MC is stopped
    Given the MC is not running
    When an operator mints a pairing link and lists sessions from the command line
    Then both commands work against the MC's stored access records
    And the minted link works once the MC starts

  @mc
  Scenario: A pairing link with limited scopes pairs with exactly those
    Given a pairing link granting only some scopes
    When a client exchanges it asking for those scopes
    Then the session holds exactly those scopes
    And a request the link cannot grant is refused before the link is used up

  @mc @priority-high
  Scenario Outline: Sensitive actions need their own scope
    Given a session without the scope "<scope>"
    When it <action>
    Then the call is refused for the missing scope

    Examples:
      | scope                  | action                                                      |
      | settings:write         | changes environment settings or keybindings                 |
      | providers:manage       | configures, signs in, installs or updates a provider        |
      | environment:maintain   | updates the server or sends it a process signal             |
      | source-control:write   | clones, pushes, switches branch or writes to a pull request |
      | filesystem:read        | browses, searches or previews workspace files               |
      | filesystem:write       | edits a file or saves a plan                                |
      | preview:operate        | controls a browser preview                                  |
      | diagnostics:read       | reads traces, host processes, resource history or usage     |
      | terminal:read          | observes a terminal's history and output                    |

  @mc
  Scenario: A terminal can be watched without being controlled
    Given a session that may read terminals but not operate them
    When it observes a terminal
    Then it sees the history and live output, including a session that has exited
    And it cannot send input, resize, clear, restart or close it

  @mc @priority-high
  Scenario: An older client keeps its connection across new scopes
    Given a client that does not know a newly added scope
    When it pairs or reads its permissions
    Then scopes it does not know are left out of what it is told
    And it stays connected, with single features denied rather than the connection

  @mc @priority-high
  Scenario Outline: An action needs its own narrower scope, not only orchestration
    Given a session with the orchestration scopes but without "<scope>"
    When it <action>
    Then the call is refused for the missing scope

    Examples:
      | scope                | action                                                     |
      | settings:write       | saves a project's scripts                                  |
      | preview:operate      | clicks, types, navigates or uploads a file in a preview    |
      | settings:write       | approves a full-access MCP client                          |
      | source-control:write | approves a full-access MCP client                          |
      | settings:write       | creates a project with scripts                             |
      | filesystem:read      | links to a file on the host                                |
      | providers:manage     | points a provider at another program                       |
      | diagnostics:read     | watches the MC's processes                                 |

  # Upstream #39027: a client that may not manage providers could sign the shared account out from chat.
  @backlog @mc @priority-high
  Scenario Outline: Signing a provider out from a thread needs the scope the settings need
    Given a session with the orchestration scopes but without "providers:manage"
    When it <does> with the text "/logout" and no attachments
    Then the call is refused for the missing scope
    And the provider stays signed in and its sessions keep running

    Examples:
      | does                                  |
      | sends a message                       |
      | edits a queued message                |
      | launches a thread                     |
      | delegates a task                      |

  # Upstream #38037: a client that could only write settings could have a saved secret sent to an
  # address of its choosing.
  @backlog @mc @priority-high
  Scenario Outline: A saved secret is sent only to the address it was saved for
    Given <secret> is saved for "https://models.example"
    When a client changes the address to "https://elsewhere.example" without giving the secret again
    Then "https://elsewhere.example" never receives the saved secret
    And the user is asked for the secret of the new address

    Examples:
      | secret                         |
      | a text generator's key         |
      | a Simlock pool's agent token   |

  # Upstream #38037: where credentials go is for clients that may manage providers, secret references included.
  @backlog @mc @priority-high
  Scenario: Pointing a setting at a stored secret needs the scope to manage providers
    Given a session with "settings:write" but without "providers:manage"
    When it points a setting or a device check at "op://vault/item/field"
    Then the call is refused for the missing scope
    And the secret is not read

  # Members are updated one at a time. A release from before a scope was split reads its
  # parent as all of it, and only the member can tell which settings a write changes.
  @mc @priority-high
  Scenario: A cluster member not yet updated does not let a client past a narrower scope
    Given a member of the MC's cluster from before "providers:manage" was split from orchestration
    And a session with the orchestration scopes but without "providers:manage"
    When it points a provider at another program on that member
    Then the call is refused, naming that member as the one to update
    And the member's provider still runs the program it did
    And a client that may manage providers can still change it there

  @backlog @mc
  Scenario: Only the viewer controlling a preview answers its file picker
    Given two viewers watch a preview and one of them controls it
    When the page opens a file picker
    Then only the controlling viewer can answer it
    And when control passes to the other viewer, the picker is offered to them

  # Upstream #36393: rejected token requests leave no DPoP replay records.
  @mc @priority-high
  Scenario: Rejected token requests leave no DPoP replay records
    Given a token exchange includes a valid proof but invalid subject credentials
    When the MC refuses the exchange
    Then it stores no replay marker for that proof

  # Upstream #37042: session cookies are Secure when the request arrived over HTTPS.
  # HAL-C2 clients do not sign in with browser cookies.
  @dropped @mc
  Scenario: A browser session over HTTPS gets a Secure cookie
    Given a browser connects over HTTPS
    When the user signs in
    Then the session cookie is restricted to secure connections

  # Upstream #35640: subscribing to the authorized clients access list loaded the snapshot before subscribing to change events, dropping concurrent grant or session updates.
  @mc
  Scenario: Access list subscriptions keep grant and session changes made while the snapshot loads
    Given a client subscribes to the authorized clients access list
    When a pairing grant or session changes while the initial snapshot is still loading
    Then the client receives that change rather than losing it between the snapshot and live updates
