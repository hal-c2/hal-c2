defmodule HalC2.Auth do
  @moduledoc """
  Client authentication, wire-compatible with earlier HAL-C2 installs so existing clients
  pair with an MC exactly as they pair with any environment.

    * A pairing token (5 minutes, single use) is exchanged at `/oauth/token` for a
      bearer access token (30 days). Tokens made in Settings → Connections are
      pairing links, listed and revocable until used.
    * The desktop app's bootstrap token (`HalC2.Desktop`) is exchanged the same way,
      as often as its window needs, for 24 hours from boot, with administrative
      scopes.
    * A bearer token buys a WebSocket ticket (5 minutes, single use), which the
      client puts in the socket URL so the long-lived token never appears there.
    * An exchange proven with a DPoP key (`HalC2.Auth.Dpop`, from any client that sends
      a proof) makes a session bound to that key for 1 hour: each request carries
      `Authorization: DPoP <token>` and a fresh proof (`authenticate/1`); a bound token
      is never accepted as a bearer. Open sockets are unaffected when it expires.
    * A session renews itself (`renew/1`, `POST /api/auth/session/renew`) for its own
      lifetime from now, keeping its token, so a saved environment stays signed in.
    * With a reusable development credential (`HAL_C2_DEV_AUTH_TOKEN`, dev builds
      only), that credential is itself an administrative session in every MC's
      own store, so one browser signs in to every worktree on a host.

  Pairing tokens and sessions are stored hashed in the MC's SQLite file, so a
  `mix hal_c2.pair` run next to a running MC can mint a pairing token too. Tickets,
  accepted DPoP proofs, open sockets and watchers live in ETS tables that outlive a
  crash of this server (`HalC2.Heir`): a proof is never accepted twice, and sockets
  stay registered. Sockets register their session (`connected/1`) so Connections can
  show which clients are online; watchers of the access list get
  `{:hal_c2_auth_access, event}` (`AuthAccessStreamEvent`, with `current` left false
  for each socket to set).
  """

  use GenServer

  alias Exqlite.Sqlite3
  alias HalC2.Auth.Scopes

  @pairing_ttl :timer.minutes(5)
  @session_ttl :timer.hours(24 * 30)
  @dpop_session_ttl :timer.hours(1)
  # The dev credential's session never expires (9999-12-31, the value earlier installs used).
  @dev_expires_at 253_402_300_799_999
  @ticket_ttl :timer.minutes(5)
  # Expired pairing tokens, sessions, tickets and proofs are dropped this often.
  @prune_every :timer.minutes(10)
  # How long noting a connection waits for the database, in ms, and how long until it is
  # tried again (`save_connections/2`).
  @brief_wait 100
  @retry_every 1_000
  @standard_scopes ~w(orchestration:read orchestration:operate terminal:operate review:write relay:read)
  @admin_scopes @standard_scopes ++ ~w(access:read access:write relay:write)
  @desktop_ttl :timer.hours(24)
  @tickets __MODULE__.Tickets
  # `{{:socket, pid}, session_id}`, `{{:watcher, pid}, entry}` (`HalC2.Watchers`) and
  # `{:revision, n}`, the last access-list event's.
  @live __MODULE__.Live
  @tables [@tickets, HalC2.Auth.Dpop.table(), @live, HalC2.Auth.ExchangeLimit.table()]
  @heir __MODULE__.Heir

  @schema [
    "CREATE TABLE IF NOT EXISTS auth_pairing (token_hash TEXT PRIMARY KEY, expires_at INTEGER NOT NULL)",
    """
    CREATE TABLE IF NOT EXISTS auth_sessions (
      token_hash TEXT PRIMARY KEY,
      scopes TEXT NOT NULL,
      label TEXT,
      created_at INTEGER NOT NULL,
      expires_at INTEGER NOT NULL
    )
    """
  ]

  # Added after the first release; `ensure_schema/1` adds them to older files.
  @columns [
    {"auth_pairing", "id", "TEXT"},
    {"auth_pairing", "label", "TEXT"},
    {"auth_pairing", "scopes", "TEXT"},
    {"auth_pairing", "created_at", "INTEGER"},
    # Credentials bound to a device key: the DPoP key thumbprint that must redeem them.
    {"auth_pairing", "proof_jkt", "TEXT"},
    # Cluster invites use pairing storage but never become client sessions.
    {"auth_pairing", "kind", "TEXT"},
    {"auth_sessions", "id", "TEXT"},
    {"auth_sessions", "last_connected_at", "INTEGER"},
    {"auth_sessions", "device_type", "TEXT"},
    {"auth_sessions", "os", "TEXT"},
    {"auth_sessions", "user_agent", "TEXT"},
    # The DPoP key thumbprint a session is bound to, or NULL for a bearer session.
    {"auth_sessions", "proof_jkt", "TEXT"},
    # What made the session: pairing, desktop-bootstrap or reusable-dev-token-child.
    {"auth_sessions", "subject", "TEXT"},
    # The address the client paired from, IPv4 unwrapped from an IPv4-mapped IPv6 one.
    {"auth_sessions", "ip_address", "TEXT"},
    # What the client last reported on connecting (`connected/2`).
    {"auth_sessions", "surface", "TEXT"},
    {"auth_sessions", "app_version", "TEXT"}
  ]

  # The heir starts first, and a restart of it takes this server with it.
  def child_spec(opts) do
    server = %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
    HalC2.Heir.supervise(@heir, server, HalC2.Auth.Supervisor)
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Creates a pairing token in the store at `path`; usable from outside the MC.
  `admin: true` pairs with the operator's scopes, for tools on the host itself.
  """
  @spec create_pairing_token(String.t(), keyword) :: String.t()
  def create_pairing_token(path, opts \\ []),
    do: path |> mint_pairing_link(opts) |> Map.fetch!("credential")

  @doc """
  Like `create_pairing_token/2`, answering the whole link (`id`, `credential`, `label`,
  `createdAt`, `expiresAt`, `scopes`). `ttl_ms` sets its lifetime (five minutes
  otherwise) and `label` names it in Settings → Connections.
  """
  @spec mint_pairing_link(String.t(), keyword) :: map
  def mint_pairing_link(path, opts \\ []) do
    scopes = if opts[:admin], do: @admin_scopes, else: @standard_scopes

    link =
      with_db(path, fn db ->
        ensure_schema(db)

        insert_pairing(
          db,
          opts[:label],
          scopes,
          opts[:ttl_ms] || @pairing_ttl,
          nil,
          "pairing-link"
        )
      end)

    Map.put(link, "scopes", scopes)
  end

  @doc """
  Issues an administrative session for `subject` straight into the store at `path`, for
  a headless client; usable from outside the MC. Answers `{id, token, scopes, expires_at}`.
  """
  def issue_session(path, subject, label \\ nil) do
    access = random_token()
    id = "session-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    created = now()

    with_db(path, fn db ->
      ensure_schema(db)

      exec(
        db,
        "INSERT INTO auth_sessions (token_hash, scopes, label, created_at, expires_at, id, device_type, subject) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'bot', ?7)",
        [
          hash(access),
          Enum.join(@admin_scopes, " "),
          label,
          created,
          created + @session_ttl,
          id,
          subject
        ]
      )
    end)

    %{id: id, token: access, scopes: @admin_scopes, expires_at: iso(created + @session_ttl)}
  end

  @doc "The pairing links waiting in the store at `path`, as Connections lists them; usable from outside the MC."
  def pairing_links(path) do
    with_db(path, &ensure_schema/1)
    links(path)
  end

  @doc "Revokes the pairing link `id` in the store at `path`; usable from outside the MC."
  def revoke_pairing_link(path, id) do
    with_db(path, fn db ->
      ensure_schema(db)
      query(db, "DELETE FROM auth_pairing WHERE id = ?1 RETURNING id", [id]) != []
    end)
  end

  @doc """
  Exchanges a pairing token for `{:ok, access_token, expires_in_s, scopes}`.
  `client` describes who asked: `label`, `device_type`, `os`, `user_agent`,
  `proof_jkt`, the DPoP key it proved and the token is bound to (a credential
  minted for a key needs that one), `proof`, that key's verified but unclaimed exchange
  proof, and `scopes` to ask for fewer than the credential grants (`{:error,
  :scope_not_granted}` when it asks for more).
  """
  @spec exchange(String.t(), map) ::
          {:ok, String.t(), pos_integer, [String.t()]}
          | :error
          | {:error, :scope_not_granted}
          | {:error, :dpop, :replay}
  def exchange(pairing_token, client \\ %{})

  def exchange(pairing_token, client) when is_binary(pairing_token) and is_map(client),
    do: GenServer.call(__MODULE__, {:exchange, pairing_token, client})

  def exchange(_pairing_token, _client), do: :error

  @doc """
  The session behind an access token, if valid. `proof_jkt` is the DPoP key it is
  bound to (nil for a bearer session); `request_session/1` checks the proof.
  """
  @spec session(String.t()) ::
          {:ok,
           %{
             id: String.t(),
             scopes: [String.t()],
             permissions: [String.t()],
             expires_at: integer,
             proof_jkt: String.t() | nil
           }}
          | :error
  def session(access_token) do
    with_db(HalC2.Store.path(), fn db ->
      case query(
             db,
             "SELECT id, scopes, expires_at, proof_jkt FROM auth_sessions WHERE token_hash = ?1",
             [hash(access_token)]
           ) do
        [[id, scopes, expires_at, jkt]] ->
          if expires_at > now(),
            do:
              {:ok,
               %{
                 id: id,
                 scopes: Scopes.load(scopes),
                 permissions: Scopes.effective(Scopes.load(scopes)),
                 expires_at: expires_at,
                 proof_jkt: jkt
               }},
            else: :error

        [] ->
          :error
      end
    end)
  end

  @doc """
  The session an HTTP request authenticates as: `Authorization: Bearer <token>` for a
  bearer session, or `Authorization: DPoP <token>` with a `DPoP` proof for this
  method and URL, signed by the session's key, naming the token (`ath`) and not
  used before. A bound token sent as a bearer is refused. Returns `{:ok, session}` or
  `{:error, reason, dpop_failure}` (`EnvironmentAuthInvalidError`'s `reason` and
  `dpopFailureReason`).
  """
  @spec authenticate(Plug.Conn.t()) :: {:ok, map} | {:error, String.t(), atom | nil}
  def authenticate(%Plug.Conn{} = conn) do
    case conn |> Plug.Conn.get_req_header("authorization") |> List.first() |> credential() do
      :missing ->
        {:error, "missing_credential", nil}

      {"bearer", token} when token != "" ->
        # The MC's own token is a local file credential: it never authenticates
        # from another machine (remote clients hold revocable paired sessions).
        cond do
          HalC2.Web.access_token?(token) and HalC2.Web.local_request?(conn) ->
            {:ok, local_session()}

          HalC2.Web.access_token?(token) ->
            {:error, "invalid_credential", nil}

          true ->
            case session(token) do
              {:ok, %{proof_jkt: nil} = session} -> {:ok, session}
              _ -> {:error, "invalid_credential", nil}
            end
        end

      {"dpop", token} when token != "" ->
        with {:ok, %{proof_jkt: jkt} = session} when is_binary(jkt) <- session(token),
             proof = conn |> Plug.Conn.get_req_header("dpop") |> List.first(),
             {:ok, _} <-
               HalC2.Auth.Dpop.verify(proof, conn.method, Plug.Conn.request_url(conn),
                 thumbprint: jkt,
                 access_token: token
               ) do
          {:ok, session}
        else
          {:error, reason} -> {:error, "invalid_credential", reason}
          _ -> {:error, "invalid_credential", :invalid_proof}
        end

      _ ->
        {:error, "invalid_credential", nil}
    end
  end

  @doc """
  An Authorization header as `{scheme, credential}`, the scheme lowercased since schemes
  are case-insensitive (RFC 9110 section 11.1), or `:missing` for no header.
  """
  @spec credential(String.t() | nil) :: :missing | {String.t(), String.t()}
  def credential(nil), do: :missing

  def credential(header) do
    case String.split(String.trim(header), " ", parts: 2) do
      [scheme, credential] -> {String.downcase(scheme), String.trim(credential)}
      [scheme] -> {String.downcase(scheme), ""}
    end
  end

  @doc """
  The session the MC's own access token stands for on HTTP: local tools (the TUI) that
  can read `<data>/access-token` get the trust `?token=` has on the socket. It has no
  stored row (`id` nil), so it is not a paired client, cannot be revoked, and its
  tickets open sockets with the MC's own token's scopes.
  """
  def local_session,
    do: %{
      id: nil,
      scopes: @admin_scopes,
      permissions: Scopes.effective(@admin_scopes),
      expires_at: @dev_expires_at,
      proof_jkt: nil
    }

  @doc "`authenticate/1` without the reason: `{:ok, session}` or `:error`."
  @spec request_session(Plug.Conn.t()) :: {:ok, map} | :error
  def request_session(%Plug.Conn{} = conn) do
    case authenticate(conn) do
      {:ok, session} -> {:ok, session}
      _ -> :error
    end
  end

  @doc """
  A WebSocket ticket for a session `request_session/1` found, or for a bearer
  access token. A DPoP-bound token alone buys nothing (#1040): its session's
  tickets are issued only through the session form, where `request_session/1`
  has checked the proof. `use` names the route it opens: `:rpc` (the client socket, `/ws`),
  `:media` (the device hub's streams and images, `ticket_scopes/1`), or nil for
  either, as clients that predate routes buy them. A DPoP session's RPC or legacy
  ticket is bound to its key, so the socket needs a fresh proof from it
  (`take_ticket/3`). Media redemption stays unbound: one ticket serves every
  image and stream of a panel.
  """
  @spec issue_ticket(String.t() | map, nil | :rpc | :media) ::
          {:ok, String.t(), integer} | :error
  def issue_ticket(session_or_token, use \\ nil)

  def issue_ticket(%{id: id} = session, use) do
    ticket = random_token()
    # A ticket never outlives the session it opens a socket for.
    expires_at = min(now() + @ticket_ttl, session[:expires_at] || @dev_expires_at)
    jkt = if use == :media, do: nil, else: session[:proof_jkt]
    :ets.insert(@tickets, {ticket, expires_at, id, use, jkt})

    # The session may have been revoked after this request read it, and the revoke may
    # have swept the tickets before this one was inserted: so check once it is in.
    if is_nil(id) or session_exists?(HalC2.Store.path(), id) do
      {:ok, ticket, expires_at}
    else
      :ets.delete(@tickets, ticket)
      :error
    end
  end

  def issue_ticket(access_token, use) when is_binary(access_token) do
    with {:ok, %{proof_jkt: nil} = session} <- session(access_token),
         do: issue_ticket(session, use),
         else: (_ -> :error)
  end

  @doc """
  Renews a session `request_session/1` found: its expiry moves to now plus its own
  lifetime (30 days bearer, 1 hour DPoP-bound), never earlier than it was, and its token
  stays the same, so open sockets and tickets are untouched. `{:ok, expires_at}`, or
  `:error` when it has expired or been revoked. The MC's own token (`local_session/0`)
  has no row and keeps its expiry.
  """
  @spec renew(map) :: {:ok, integer} | :error
  def renew(%{id: nil, expires_at: expires_at}), do: {:ok, expires_at}
  def renew(%{id: id}), do: GenServer.call(__MODULE__, {:renew, id})

  @doc """
  The client sessions in the store at `path`, as `GET /api/auth/clients` lists them
  (without `connected`, which only the running MC knows); usable from outside the MC.
  """
  def list_sessions(path) do
    with_db(path, fn db ->
      ensure_schema(db)
      session_rows(db, MapSet.new(), "expires_at > ?1", [now()])
    end)
  end

  @doc """
  Revokes the session `id` in the store at `path`; usable from outside the MC. Its
  next ticket or request fails, and a running MC's open sockets close.
  """
  def revoke_session(path, id) do
    revoked = revoke(path, "id = ?1", [id])
    close_sockets(nil, revoked)
    revoked != []
  end

  @doc """
  Consumes a ticket that opens the client socket; each ticket opens one socket, for its
  session. A ticket bound to a DPoP key needs `proof`, `{dpop_proof, method, url}` of the
  upgrade request, signed by that key and naming the ticket (`ath`). A refused ticket
  stays usable by its owner.
  """
  @spec take_ticket(String.t(), {String.t(), String.t(), String.t()} | nil) ::
          {:ok, String.t() | nil} | :error
  def take_ticket(ticket, proof \\ nil) do
    now = now()

    with [{_, expires_at, session_id, use, jkt}] when expires_at > now and use != :media <-
           :ets.lookup(@tickets, ticket),
         :ok <- ticket_proof(jkt, ticket, proof),
         [_] <- :ets.take(@tickets, ticket) do
      {:ok, session_id}
    else
      _ -> :error
    end
  end

  defp ticket_proof(nil, _ticket, _proof), do: :ok
  defp ticket_proof(_jkt, _ticket, nil), do: :error

  defp ticket_proof(jkt, ticket, {proof, method, url}) do
    with {:ok, _} <-
           HalC2.Auth.Dpop.verify(proof, method, url, thumbprint: jkt, access_token: ticket),
         do: :ok
  end

  @doc """
  A media ticket's session scopes, leaving the ticket usable: `{:ok, scopes}`.
  The device hub proxy (`HalC2.Devices.Proxy`) authenticates every stream and image
  of a Device panel with one ticket.
  """
  @spec ticket_scopes(String.t()) :: {:ok, [String.t()]} | :error
  def ticket_scopes(ticket) do
    now = now()

    case :ets.lookup(@tickets, ticket) do
      [{_, expires_at, _, _, _}] when expires_at <= now ->
        :error

      # An RPC ticket opens only the client socket.
      [{_, _, _, :rpc, _}] ->
        :error

      # A ticket bought with the MC's access token (`local_session/0`).
      [{_, _, nil, _, _}] ->
        {:ok, Scopes.effective(@admin_scopes)}

      [{_, _, session_id, _, _}] ->
        session_scopes(session_id)

      _ ->
        :error
    end
  end

  def standard_scopes, do: @standard_scopes

  @doc "What a session may do (`HalC2.Auth.Scopes.effective/1`), while it is valid: `{:ok, scopes}`."
  @spec session_scopes(String.t()) :: {:ok, [String.t()]} | :error
  def session_scopes(session_id) do
    with_db(HalC2.Store.path(), fn db ->
      case query(db, "SELECT scopes, expires_at FROM auth_sessions WHERE id = ?1", [session_id]) do
        [[scopes, expires_at]] ->
          if expires_at > now(), do: {:ok, Scopes.effective(Scopes.load(scopes))}, else: :error

        [] ->
          :error
      end
    end)
  end

  @doc "Who `session_id` was granted to (`pairing-link`, `desktop-bootstrap`, ...), or nil."
  def session_subject(nil), do: nil

  def session_subject(session_id) do
    with_db(HalC2.Store.path(), fn db ->
      case query(db, "SELECT subject FROM auth_sessions WHERE id = ?1", [session_id]) do
        [[subject]] -> subject
        [] -> nil
      end
    end)
  end

  @doc """
  Called by a socket of `session_id` once open; it counts as connected until it exits.
  `client` is what it reported on the upgrade URL (`client_report/1`); what it left out
  keeps what an earlier connection reported.
  """
  def connected(session_id, client \\ %{}),
    do: GenServer.cast(__MODULE__, {:connected, session_id, self(), client})

  @surfaces ~w(web desktop mobile cli)

  @doc """
  The surface and app version a client reports next to its ticket, `clientSurface` and
  `clientAppVersion`, as `%{surface:, app_version:}`: unknown surfaces and blank or
  over-long versions are left out, as upstream's server does.
  """
  def client_report(params) do
    # A query like `clientAppVersion[]=x` parses to a list; only a string is a version.
    version =
      case params["clientAppVersion"] do
        v when is_binary(v) -> String.trim(v)
        _ -> ""
      end

    %{
      surface: if(params["clientSurface"] in @surfaces, do: params["clientSurface"]),
      app_version: if(version != "" and String.length(version) <= 64, do: version)
    }
  end

  # The address a request came from as clients list it, IPv4 unwrapped.
  defp client_address(nil), do: nil

  defp client_address(ip) do
    ip =
      case ip do
        {0, 0, 0, 0, 0, 0xFFFF, _, _} -> :inet.ipv4_mapped_ipv6_address(ip)
        ip -> ip
      end

    to_string(:inet.ntoa(ip))
  end

  @doc """
  What people call the device of `session_id`, or nil: its label, else its device type,
  trimmed. Pairing takes them as given, so a blank one counts as none.
  """
  def device_name(session_id) do
    with_db(HalC2.Store.path(), fn db ->
      case query(db, "SELECT label, device_type FROM auth_sessions WHERE id = ?1", [session_id]) do
        [[label, device_type]] -> named(label) || named(device_type)
        [] -> nil
      end
    end)
  end

  defp named(nil), do: nil

  defp named(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @doc "Creates a pairing link for a trusted MC operation, with its one-time credential."
  def create_pairing_link(input), do: GenServer.call(__MODULE__, {:create_link, input})

  @doc """
  Creates a pairing link for an authenticated client. `creator_scopes` must come from
  the client's verified session, never from its request.
  """
  def create_pairing_link(input, creator_scopes),
    do: GenServer.call(__MODULE__, {:create_link, input, creator_scopes})

  @doc "Creates a one-time credential usable only by the cluster join protocol."
  def create_cluster_invite, do: GenServer.call(__MODULE__, :create_cluster_invite)

  @doc "Whether a live cluster invite has this public id."
  def cluster_invite?(id), do: GenServer.call(__MODULE__, {:cluster_invite, id})

  @doc """
  Whether `exchange/2` could grant `token` now: the dev or desktop credential, or a
  live pairing credential, whatever key it is bound to. It reads and spends nothing,
  so the router can let a known grant through a limited client (#1037). Auth answers
  the dev and desktop credentials from memory. A pairing credential is read by the
  caller on a short-lived connection of its own: one indexed select, plus the
  open and close that `session/1` already pays on every bearer request. So a
  limited client's guesses cost what any bad bearer token costs, run in parallel,
  and never queue store work on Auth. No cache of pairing hashes: links are also
  created and revoked from outside the MC (`create_pairing_token/2`,
  `revoke_pairing_link/2`), so it would miss them.
  """
  def grant_known?(token) when is_binary(token) do
    case GenServer.call(__MODULE__, {:grant_known, token}) do
      :store -> with_db(HalC2.Store.path(), &live_pairing?(&1, token))
      known -> known
    end
  end

  def grant_known?(_token), do: false

  @doc """
  Consumes a cluster invite when its HMAC matches `message`. Verification and deletion
  happen in one transaction; an ordinary pairing exchange cannot consume the row.
  """
  def consume_cluster_invite(id, proof, message),
    do: GenServer.call(__MODULE__, {:consume_cluster_invite, id, proof, message})

  @doc "`GET /api/auth/pairing-links`."
  def pairing_links, do: GenServer.call(__MODULE__, :links)

  @doc "`POST /api/auth/pairing-links/revoke`."
  def revoke_pairing_link(id), do: GenServer.call(__MODULE__, {:revoke_link, id})

  @doc "`GET /api/auth/clients`: `AuthClientSession`s, `current` false."
  def clients, do: GenServer.call(__MODULE__, :clients)

  @doc "`POST /api/auth/clients/revoke`."
  def revoke_client(id), do: GenServer.call(__MODULE__, {:revoke_client, id})

  @doc "`POST /api/auth/clients/revoke-others`: every session but `keep`."
  def revoke_other_clients(keep), do: GenServer.call(__MODULE__, {:revoke_others, keep})

  @doc """
  Drops what has expired: pairing tokens, sessions, tickets and DPoP replay records.
  Nothing expired is visible to a reader, so this only bounds what the MC keeps; it
  runs every ten minutes. Returns how many of each it dropped.
  """
  def prune, do: GenServer.call(__MODULE__, :prune)

  @doc """
  Watches the access list under `ref` (`HalC2.Watchers`); replies with its revision and
  snapshot.
  """
  def subscribe(pid, ref \\ nil), do: GenServer.call(__MODULE__, {:subscribe, pid, ref})
  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  # --- server ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    held = HalC2.Heir.claim(@heir, @tables)
    options = [:named_table, :public, write_concurrency: true] ++ HalC2.Heir.option(@heir)
    for name <- @tables, name not in held, do: :ets.new(name, options)

    # A replay table created fresh means a new VM: proofs it could have accepted
    # before booting are refused, since nothing remembers claiming them (#1034).
    if HalC2.Auth.Dpop.table() not in held,
      do: HalC2.Auth.Dpop.note_boot(div(now(), 1000))

    # Sockets and watchers of the last run stay registered.
    for [pid] <- :ets.match(@live, {{:socket, :"$1"}, :_}), do: Process.monitor(pid)

    for {{:watcher, pid}, entry} <- :ets.match_object(@live, {{:watcher, :_}, :_}),
        do: :ets.insert(@live, {{:watcher, pid}, HalC2.Watchers.monitor_entry(entry, pid)})

    path = HalC2.Store.path()
    with_db(path, &ensure_schema/1)
    dev = dev_credential(path)
    revoked = revoke(path, "subject = ?1 AND id IS NOT ?2", ["reusable-dev-token", dev[:id]])

    desktop =
      case Application.get_env(:hal_c2, :desktop_token) do
        nil ->
          Application.delete_env(:hal_c2, :desktop_token_expires_at)
          nil

        token ->
          expires_at =
            Application.get_env(:hal_c2, :desktop_token_expires_at) || now() + @desktop_ttl

          Application.put_env(:hal_c2, :desktop_token_expires_at, expires_at)
          %{hash: hash(token), expires_at: expires_at}
      end

    state = %{path: path, desktop: desktop, dev: dev}
    close_sockets(state, revoked)
    Process.send_after(self(), :prune, @prune_every)

    {:ok, broadcast(state, removed_clients(revoked))}
  end

  @impl true
  def handle_call({:exchange, token, client}, _from, state) do
    # One transaction: the token is spent only if its session is created with it.
    {reply, events, replaced} =
      with_db(state.path, fn db ->
        transaction(db, fn ->
          case grant(db, token, client, state) do
            {:ok, granted, subject, events} ->
              requested = client[:scopes] || granted

              if Scopes.covers?(granted, requested) do
                case HalC2.Auth.Dpop.claim(client[:proof]) do
                  :ok ->
                    # Desktop restarts forget the previous token, so its session is replaced.
                    replaced =
                      if subject == "desktop-bootstrap",
                        do: revoke_rows(db, "subject = ?1", [subject]),
                        else: []

                    {reply, created} = create_session(db, requested, subject, client, state)
                    {reply, events ++ removed_clients(replaced) ++ created, replaced}

                  {:error, :replay} ->
                    {:rollback, {{:error, :dpop, :replay}, [], []}}
                end
              else
                {:rollback, {{:error, :scope_not_granted}, [], []}}
              end

            {:error, events} ->
              {:error, events, []}
          end
        end)
      end)

    drop_tickets(replaced)
    close_sockets(state, replaced)
    {:reply, reply, broadcast(state, events)}
  end

  def handle_call(:create_cluster_invite, _from, state) do
    create_link(
      %{"label" => "Cluster invite"},
      ~w(access:write terminal:operate),
      state,
      "cluster-invite"
    )
  end

  def handle_call({:cluster_invite, id}, _from, state) when is_binary(id) do
    found =
      with_db(state.path, fn db ->
        query(
          db,
          "SELECT 1 FROM auth_pairing WHERE id = ?1 AND kind = 'cluster-invite' AND expires_at > ?2",
          [id, now()]
        ) != []
      end)

    {:reply, found, state}
  end

  def handle_call({:grant_known, token}, _from, state) do
    known =
      cond do
        state.dev != nil and :crypto.hash_equals(hash(token), state.dev.hash) ->
          true

        state.desktop != nil and :crypto.hash_equals(hash(token), state.desktop.hash) ->
          state.desktop.expires_at > now()

        true ->
          :store
      end

    {:reply, known, state}
  end

  def handle_call({:consume_cluster_invite, id, proof, message}, _from, state)
      when is_binary(id) and is_binary(proof) and is_binary(message) do
    {reply, events} =
      with_db(state.path, fn db ->
        transaction(db, fn ->
          with [[stored, expires]] <-
                 query(
                   db,
                   "SELECT token_hash, expires_at FROM auth_pairing WHERE id = ?1 AND kind = 'cluster-invite'",
                   [id]
                 ),
               true <- expires > now(),
               {:ok, key} <- Base.decode16(stored, case: :lower),
               expected <- :crypto.mac(:hmac, :sha256, key, message),
               true <-
                 byte_size(proof) == byte_size(expected) and :crypto.hash_equals(proof, expected),
               [[^id]] <-
                 query(
                   db,
                   "DELETE FROM auth_pairing WHERE id = ?1 AND kind = 'cluster-invite' RETURNING id",
                   [id]
                 ) do
            {:ok, [event("pairingLinkRemoved", %{"id" => id})]}
          else
            _ -> {{:error, :link_invalid}, []}
          end
        end)
      end)

    {:reply, reply, broadcast(state, events)}
  end

  def handle_call({:create_link, input, creator_scopes}, _from, state) do
    case delegated_scopes(Map.get(input, "scopes", @standard_scopes), creator_scopes) do
      {:ok, scopes} -> create_link(input, scopes, state)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:create_link, input}, _from, state) do
    scopes = Enum.filter(input["scopes"] || @standard_scopes, &(&1 in Scopes.all()))
    create_link(input, scopes, state)
  end

  def handle_call(:prune, _from, state) do
    {counts, expired} = prune_expired(state.path)
    {:reply, counts, broadcast(state, removed_clients(expired))}
  end

  def handle_call(:links, _from, state), do: {:reply, links(state.path), state}

  def handle_call({:revoke_link, id}, _from, state) do
    revoked =
      with_db(state.path, fn db ->
        query(db, "DELETE FROM auth_pairing WHERE id = ?1 RETURNING id", [id]) != []
      end)

    events = if revoked, do: [event("pairingLinkRemoved", %{"id" => id})], else: []
    {:reply, revoked, broadcast(state, events)}
  end

  def handle_call(:clients, _from, state), do: {:reply, clients(state), state}

  def handle_call({:renew, id}, _from, state) do
    now = now()

    renewed =
      with_db(state.path, fn db ->
        query(
          db,
          """
          UPDATE auth_sessions
          SET expires_at = MAX(expires_at, CASE WHEN proof_jkt IS NULL THEN ?2 ELSE ?3 END)
          WHERE id = ?1 AND expires_at > ?4
          RETURNING expires_at
          """,
          [id, now + @session_ttl, now + @dpop_session_ttl, now]
        )
      end)

    case renewed do
      [[expires_at]] -> {:reply, {:ok, expires_at}, broadcast(state, client_events(state, id))}
      [] -> {:reply, :error, state}
    end
  end

  def handle_call({:revoke_client, id}, _from, state) do
    revoked = revoke(state.path, "id = ?1", [id])
    close_sockets(state, revoked)
    {:reply, revoked != [], broadcast(state, removed_clients(revoked))}
  end

  def handle_call({:revoke_others, keep}, _from, state) do
    revoked = revoke(state.path, "id IS NOT ?1", [keep])
    close_sockets(state, revoked)
    {:reply, length(revoked), broadcast(state, removed_clients(revoked))}
  end

  def handle_call({:subscribe, pid, ref}, _from, state) do
    entry =
      case :ets.lookup(@live, {:watcher, pid}) do
        [{_, entry}] -> entry
        [] -> nil
      end

    :ets.insert(@live, {{:watcher, pid}, HalC2.Watchers.add_entry(entry, pid, ref)})

    snapshot = %{"pairingLinks" => links(state.path), "clientSessions" => clients(state)}
    {:reply, {:ok, revision(), snapshot}, state}
  end

  defp create_link(input, scopes, state, kind \\ "pairing-link") do
    with {:ok, ttl} <- link_ttl(input["ttlMs"]) do
      link =
        with_db(
          state.path,
          &insert_pairing(&1, input["label"], scopes, ttl, input["proofKeyThumbprint"], kind)
        )

      listed =
        Map.drop(link, ["credential"])
        |> Map.merge(%{"subject" => input["subject"] || "pairing-link"})
        |> Map.merge(granted(scopes))

      state = broadcast(state, [event("pairingLinkUpserted", listed)])
      {:reply, {:ok, Map.take(link, ~w(id credential label expiresAt))}, state}
    else
      :error -> {:reply, {:error, :invalid_ttl}, state}
    end
  end

  defp link_ttl(nil), do: {:ok, @pairing_ttl}
  defp link_ttl(ttl) when is_integer(ttl) and ttl >= 1_000 and ttl <= 86_400_000, do: {:ok, ttl}
  defp link_ttl(_ttl), do: :error

  defp delegated_scopes(requested, creator) do
    creator = if creator == :all, do: @admin_scopes, else: creator

    if is_list(requested) and requested != [] and is_list(creator) and
         Enum.all?(requested, &(&1 in Scopes.all())) and requested == Enum.uniq(requested) and
         Scopes.covers?(creator, requested),
       do: {:ok, requested},
       else: {:error, :invalid_scope}
  end

  @impl true
  def handle_cast({:connected, id, socket, client}, state) do
    # The socket read its session before it connected, so a revoke may have come first:
    # it is told to close, as the sockets open at a revoke are.
    if session_exists?(state.path, id) do
      Process.monitor(socket)
      :ets.insert(@live, {{:socket, socket}, id})
      connection = {id, now(), client}

      state =
        case state do
          %{unsaved: earlier} -> %{state | unsaved: earlier ++ [connection]}
          _ -> save_connections(state, [connection])
        end

      {:noreply, broadcast(state, client_events(state, id))}
    else
      send(socket, {:hal_c2_session_revoked, id})
      {:noreply, state}
    end
  end

  def handle_cast({:unsubscribe, pid, ref}, state) do
    with [{key, entry}] <- :ets.lookup(@live, {:watcher, pid}) do
      case HalC2.Watchers.remove_entry(entry, ref) do
        nil -> :ets.delete(@live, key)
        entry -> :ets.insert(@live, {key, entry})
      end
    end

    {:noreply, state}
  end

  def handle_info(:prune, state) do
    {_counts, expired} = prune_expired(state.path)
    Process.send_after(self(), :prune, @prune_every)
    {:noreply, broadcast(state, removed_clients(expired))}
  end

  # Connections a slow save kept out of the store (`save_connections/2`).
  def handle_info(:save_connections, state) do
    connections = Map.get(state, :unsaved, [])

    case save_connections(state, connections) do
      %{unsaved: _} = state ->
        {:noreply, state}

      state ->
        ids = connections |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
        {:noreply, broadcast(state, Enum.flat_map(ids, &client_events(state, &1)))}
    end
  end

  # A watcher left, or a socket closed (its session may now be offline).
  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    :ets.delete(@live, {:watcher, pid})

    events =
      case :ets.take(@live, {:socket, pid}) do
        [{_, session}] -> client_events(state, session)
        [] -> []
      end

    {:noreply, broadcast(state, events)}
  end

  # The heir handing back the tables `init` claimed.
  def handle_info({:"ETS-TRANSFER", _table, _from, _data}, state), do: {:noreply, state}

  # --- store -------------------------------------------------------------------

  # Notes when sessions connected and what their clients reported: `{id, at, report}`,
  # oldest first. Those a slow save keeps out of the store wait in `:unsaved` for
  # `:save_connections`, as everyone who asks Auth something would wait for that save
  # otherwise.
  defp save_connections(state, connections) do
    saved =
      try_write(state.path, fn db ->
        for {id, at, client} <- connections do
          exec(
            db,
            "UPDATE auth_sessions SET last_connected_at = ?1, surface = COALESCE(?3, surface), app_version = COALESCE(?4, app_version) WHERE id = ?2",
            [at, id, client[:surface], client[:app_version]]
          )
        end
      end)

    if saved == :busy do
      Process.send_after(self(), :save_connections, @retry_every)
      Map.put(state, :unsaved, connections)
    else
      Map.delete(state, :unsaved)
    end
  end

  defp prune_expired(path) do
    now = now()

    {pairing, expired} =
      with_db(path, fn db ->
        {length(query(db, "DELETE FROM auth_pairing WHERE expires_at <= ?1 RETURNING 1", [now])),
         for(
           [id] <-
             query(db, "DELETE FROM auth_sessions WHERE expires_at <= ?1 RETURNING id", [now]),
           do: id
         )}
      end)

    # Counted first: a ticket never outlives its session, so the ones of a session that
    # ran out are among the expired, and `drop_tickets/1` would leave nothing to count.
    # Three-element tickets are from before tickets named their route.
    tickets =
      :ets.select_delete(@tickets, [
        {{:_, :"$1", :_, :_, :_}, [{:"=<", :"$1", now}], [true]},
        {{:_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}
      ])

    # A session that ran out takes the sockets it opened with it.
    drop_tickets(expired)
    close_sockets(nil, expired)
    sessions = length(expired)

    counts = %{
      pairing: pairing,
      sessions: sessions,
      tickets: tickets,
      proofs: HalC2.Auth.Dpop.prune(),
      exchange_failures: HalC2.Auth.ExchangeLimit.prune()
    }

    # The ids come back so the caller tells watchers each client is gone: the closed
    # sockets' `:DOWN` finds no row left to report.
    {counts, expired}
  end

  defp insert_pairing(
         db,
         label,
         scopes,
         ttl,
         proof_jkt,
         kind
       ) do
    # A cluster invite is pasted by an operator between machines and admits an MC.
    token = if kind == "cluster-invite", do: random_token(), else: pairing_token()
    id = "pairing-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    created = now()

    exec(
      db,
      "INSERT INTO auth_pairing (token_hash, expires_at, id, label, scopes, created_at, proof_jkt, kind) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
      [hash(token), created + ttl, id, label, Scopes.store(scopes), created, proof_jkt, kind]
    )

    %{
      "id" => id,
      "credential" => token,
      "createdAt" => iso(created),
      "expiresAt" => iso(created + ttl)
    }
    |> put_present("label", label)
  end

  # What a credential grants: `{:ok, scopes, subject, events}` or `{:error, events}`.
  defp grant(db, token, client, state) do
    cond do
      state.dev != nil and :crypto.hash_equals(hash(token), state.dev.hash) ->
        # Revoking the dev session on this MC stops it here, not on other MCs.
        case query(db, "SELECT 1 FROM auth_sessions WHERE id = ?1", [state.dev.id]) do
          [_] -> {:ok, @admin_scopes, "reusable-dev-token-child", []}
          [] -> {:error, []}
        end

      state.desktop != nil and :crypto.hash_equals(hash(token), state.desktop.hash) ->
        if state.desktop.expires_at > now(),
          do: {:ok, @admin_scopes, "desktop-bootstrap", []},
          else: {:error, []}

      true ->
        # A credential bound to a device's key stays unused for anyone else.
        case query(
               db,
               """
               DELETE FROM auth_pairing
               WHERE token_hash = ?1 AND (proof_jkt IS NULL OR proof_jkt = ?2)
                 AND (kind IS NULL OR kind = 'pairing-link')
               RETURNING expires_at, id, scopes
               """,
               [hash(typed(token)), client[:proof_jkt]]
             ) do
          [[expires_at, id, scopes]] when expires_at > 0 ->
            removed = [event("pairingLinkRemoved", %{"id" => id})]

            if expires_at > now(),
              do: {:ok, scopes(scopes), "pairing", removed},
              else: {:error, removed}

          _ ->
            {:error, []}
        end
    end
  end

  defp live_pairing?(db, token) do
    query(
      db,
      """
      SELECT 1 FROM auth_pairing
      WHERE token_hash = ?1 AND (kind IS NULL OR kind = 'pairing-link') AND expires_at > ?2
      """,
      [hash(typed(token)), now()]
    ) != []
  end

  defp create_session(db, scopes, subject, client, state) do
    access = random_token()
    id = "session-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    created = now()
    ttl = if client[:proof_jkt], do: @dpop_session_ttl, else: @session_ttl

    exec(
      db,
      """
      INSERT INTO auth_sessions (token_hash, scopes, label, created_at, expires_at, id, device_type, os, user_agent, proof_jkt, subject, ip_address)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
      """,
      [
        hash(access),
        Scopes.store(scopes),
        client[:label],
        created,
        created + ttl,
        id,
        client[:device_type],
        client[:os],
        client[:user_agent],
        client[:proof_jkt],
        subject,
        client_address(client[:ip])
      ]
    )

    upserted =
      for client <- session_rows(db, online(state), "id = ?1", [id]),
          do: event("clientUpserted", client)

    {{:ok, access, div(ttl, 1000), scopes}, upserted}
  end

  # The reusable development credential, as a session of its own in this MC's store
  # (created once; a revoked one comes back on the next start).
  defp dev_credential(path) do
    case Application.get_env(:hal_c2, :dev_auth_token) do
      token when is_binary(token) and token != "" ->
        id = "dev-auth-" <> hash(token)

        with_db(path, fn db ->
          exec(
            db,
            """
            INSERT OR IGNORE INTO auth_sessions (token_hash, scopes, label, created_at, expires_at, id, device_type, subject)
            VALUES (?1, ?2, 'Reusable dev token', ?3, ?4, ?5, 'unknown', 'reusable-dev-token')
            """,
            [hash(token), Enum.join(@admin_scopes, " "), now(), @dev_expires_at, id]
          )
        end)

        %{hash: hash(token), id: id}

      _ ->
        nil
    end
  end

  defp links(path) do
    with_db(path, fn db ->
      for [id, label, scopes, created, expires] <-
            query(
              db,
              "SELECT id, label, scopes, created_at, expires_at FROM auth_pairing WHERE expires_at > ?1 AND id IS NOT NULL ORDER BY created_at",
              [now()]
            ) do
        %{
          "id" => id,
          "subject" => "pairing-link",
          "createdAt" => iso(created || expires - @pairing_ttl),
          "expiresAt" => iso(expires)
        }
        |> Map.merge(granted(scopes(scopes)))
        |> put_present("label", label)
      end
    end)
  end

  # Administrators first, then the connected, then the newest. A client whose session ran
  # out stays listed while a socket it opened is open (`prune_expired/1` closes those).
  defp clients(state) do
    online = online(state)
    open = MapSet.to_list(online)
    marks = Enum.map_join(Enum.with_index(open, 2), ",", fn {_, i} -> "?#{i}" end)
    expired = if open == [], do: "", else: " OR id IN (#{marks})"

    state.path
    |> with_db(&session_rows(&1, online, "expires_at > ?1" <> expired, [now() | open]))
    |> Enum.sort_by(& &1["issuedAt"], :desc)
    |> Enum.sort_by(&{"access:write" not in &1["scopes"], not &1["connected"]})
  end

  defp online(_state), do: MapSet.new(:ets.match(@live, {{:socket, :_}, :"$1"}), &hd/1)

  defp session_rows(db, online, where, args) do
    for [id, scopes, label, created, expires, last, device, os, agent, jkt, ip, surface, version] <-
          query(
            db,
            "SELECT id, scopes, label, created_at, expires_at, last_connected_at, device_type, os, user_agent, proof_jkt, ip_address, surface, app_version FROM auth_sessions WHERE #{where} ORDER BY created_at",
            args
          ) do
      %{
        "sessionId" => id,
        "subject" => "client",
        "method" => session_method(jkt),
        "client" =>
          %{"deviceType" => device || device_type(agent)}
          |> put_present("label", label)
          |> put_present("os", os)
          |> put_present("userAgent", agent)
          |> put_present("ipAddress", ip)
          |> put_present("surface", surface)
          |> put_present("appVersion", version),
        "issuedAt" => iso(created),
        "expiresAt" => iso(expires),
        "lastConnectedAt" => last && iso(last),
        "connected" => MapSet.member?(online, id),
        "current" => false
      }
      |> Map.merge(granted(Scopes.load(scopes)))
    end
  end

  # Deletes matching sessions, returning their ids.
  defp revoke(path, where, args),
    do: path |> with_db(&revoke_rows(&1, where, args)) |> drop_tickets()

  # The ids of the sessions deleted; their tickets go once that commits (`drop_tickets/1`).
  defp revoke_rows(db, where, args),
    do:
      for(
        [id] <- query(db, "DELETE FROM auth_sessions WHERE #{where} RETURNING id", args),
        do: id
      )

  # The tickets a revoked session already bought go with it: a ticket opens a socket
  # for its session, so one outliving the session would let a revoked client in.
  defp drop_tickets(ids) do
    if :ets.whereis(@tickets) != :undefined do
      for id <- ids, do: :ets.match_delete(@tickets, {:_, :_, id, :_, :_})
    end

    ids
  end

  # A revoked session's open sockets close (`HalC2.Web.Socket`) rather than outlive it.
  defp close_sockets(_state, ids) do
    if :ets.whereis(@live) != :undefined do
      for [socket, id] <- :ets.match(@live, {{:socket, :"$1"}, :"$2"}),
          id in ids,
          do: send(socket, {:hal_c2_session_revoked, id})
    end
  end

  defp removed_clients(ids), do: for(id <- ids, do: event("clientRemoved", %{"sessionId" => id}))

  defp client_events(state, id) do
    with_db(state.path, fn db ->
      for client <- session_rows(db, online(state), "id = ?1", [id]),
          do: event("clientUpserted", client)
    end)
  end

  @doc "How a session authenticates (`sessionMethod`): with or without a DPoP key."
  def session_method(nil), do: "bearer-access-token"
  def session_method(_jkt), do: "dpop-access-token"

  defp device_type(nil), do: "unknown"

  defp device_type(agent) do
    cond do
      agent =~ ~r/iPad|Tablet/i -> "tablet"
      agent =~ ~r/Mobile|iPhone|Android/i -> "mobile"
      agent =~ ~r/bot|curl|wget|Elixir|node/i -> "bot"
      true -> "desktop"
    end
  end

  # --- events ------------------------------------------------------------------

  # `{type, payload}`, numbered when broadcast.
  defp event(type, payload), do: {type, payload}

  defp broadcast(state, []), do: state

  defp broadcast(state, events) do
    Enum.reduce(events, state, fn {type, payload}, state ->
      revision = :ets.update_counter(@live, :revision, 1, {:revision, 0})
      message = %{"version" => 1, "revision" => revision, "type" => type, "payload" => payload}

      for {{:watcher, pid}, entry} <- :ets.match_object(@live, {{:watcher, :_}, :_}),
          do: HalC2.Watchers.tell(pid, entry, {:hal_c2_auth_access, message})

      state
    end)
  end

  defp revision do
    case :ets.lookup(@live, :revision) do
      [{_, revision}] -> revision
      [] -> 0
    end
  end

  # --- helpers -----------------------------------------------------------------

  @doc """
  Creates in `db` every table and column of this release that it lacks, and fills what
  older rows left out. `HalC2.StoreGuard` asks it what the format is.
  """
  @spec ensure_schema(reference) :: term
  def ensure_schema(db) do
    Enum.each(@schema, &(:ok = Sqlite3.execute(db, &1)))

    for {table, column, type} <- @columns do
      existing = for [_, name | _] <- query(db, "PRAGMA table_info(#{table})", []), do: name

      unless column in existing,
        do: :ok = Sqlite3.execute(db, "ALTER TABLE #{table} ADD COLUMN #{column} #{type}")
    end

    # Rows written before sessions and links had ids.
    exec(
      db,
      "UPDATE auth_sessions SET id = 'session-' || substr(token_hash, 1, 16) WHERE id IS NULL",
      []
    )

    exec(
      db,
      "UPDATE auth_pairing SET id = 'pairing-' || substr(token_hash, 1, 12) WHERE id IS NULL",
      []
    )

    # Pending invites made before the cluster-only kind existed (`Cluster.invite/1` made
    # them as pairing links with this label) must not become sessions after an upgrade.
    # Every row written since names its kind, so a row without one is from before.
    exec(
      db,
      "UPDATE auth_pairing SET kind = 'cluster-invite' WHERE kind IS NULL AND label = 'Cluster invite'",
      []
    )
  end

  defp session_exists?(path, id),
    do: with_db(path, &(query(&1, "SELECT 1 FROM auth_sessions WHERE id = ?1", [id]) != []))

  defp scopes(nil), do: @standard_scopes
  defp scopes(text), do: Scopes.load(text)

  @doc """
  A grant as clients are told it: `scopes` in the legacy vocabulary older clients
  decode, and `permissions`, everything it may do (`HalC2.Auth.Scopes`).
  """
  @spec granted([String.t()]) :: %{String.t() => [String.t()]}
  def granted(scopes),
    do: %{"scopes" => Scopes.told(scopes), "permissions" => Scopes.effective(scopes)}

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp random_token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  @pairing_alphabet "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"

  # Twelve characters a person can type from another screen, with no look-alikes such as
  # 0 and O or 1 and I (upstream's alphabet). 32 symbols divide a byte evenly, so each is
  # equally likely: 60 bits, for a credential that works once and briefly.
  defp pairing_token,
    do:
      for(<<b <- :crypto.strong_rand_bytes(12)>>,
        into: "",
        do: <<:binary.at(@pairing_alphabet, rem(b, 32))>>
      )

  # A hand-typed pairing token in any letter case, with spaces or hyphens between groups
  # (`k7qx-2mrp 9twd`). Tokens minted before these were 43 case-sensitive characters, and
  # may hold hyphens of their own, so only what folds to the twelve-character form is
  # folded; anything else is looked up as given.
  defp typed(token) do
    folded = token |> String.replace(~r/[\s-]/u, "") |> String.upcase()
    if folded =~ ~r/\A[2-9A-HJ-NP-Z]{12}\z/, do: folded, else: token
  end

  defp hash(token), do: Base.encode16(:crypto.hash(:sha256, token), case: :lower)

  @doc """
  The time every expiry here is judged by, in milliseconds. The wall clock, unless the
  `:auth_now` application setting holds a fixed time, which the property tests move.
  """
  def now do
    case Application.get_env(:hal_c2, :auth_now) do
      nil -> System.os_time(:millisecond)
      ms -> ms
    end
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp with_db(path, fun) do
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")

    try do
      fun.(db)
    after
      Sqlite3.close(db)
    end
  end

  # Writes at once, or answers `:busy` when a save has held the database for `@brief_wait`.
  defp try_write(path, fun) do
    with_db(path, fn db ->
      :ok = Sqlite3.execute(db, "PRAGMA busy_timeout = #{@brief_wait}")

      case Sqlite3.execute(db, "BEGIN IMMEDIATE") do
        :ok ->
          result = fun.(db)
          :ok = Sqlite3.execute(db, "COMMIT")
          result

        {:error, reason} ->
          if to_string(reason) =~ ~r/locked|busy/i,
            do: :busy,
            else: raise("the store at #{path} could not be written: #{reason}")
      end
    end)
  end

  # All or nothing: `fun` returning `{:rollback, result}` rolls the statements back and
  # returns `result`; an exception in it rolls them back, then propagates.
  defp transaction(db, fun) do
    :ok = Sqlite3.execute(db, "BEGIN IMMEDIATE")

    try do
      case fun.() do
        {:rollback, result} ->
          :ok = Sqlite3.execute(db, "ROLLBACK")
          result

        result ->
          :ok = Sqlite3.execute(db, "COMMIT")
          result
      end
    rescue
      error ->
        Sqlite3.execute(db, "ROLLBACK")
        reraise error, __STACKTRACE__
    end
  end

  defp query(db, sql, args) do
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(stmt, args)
    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    Sqlite3.release(db, stmt)
    rows
  end

  defp exec(db, sql, args), do: query(db, sql, args) && :ok
end
