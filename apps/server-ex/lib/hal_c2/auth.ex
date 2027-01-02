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

  This server is the only writer of sign-ins in the MC, and one save elsewhere can hold
  the database for longer than a caller waits. A write that finds it held waits its turn
  in a queue (`ask/3`) while questions are answered as ever, and its caller hears within
  `@patience` either way: a write refused with `{:error, :busy}` was not made and never
  will be. A revoke is carried out whoever still waits for it: from the moment it is
  asked for, the session is refused and its sockets close, and `{:error, :revoke_waits}`
  says it is not saved yet. What is refused so is kept in ETS, so a crash of this server
  forgets no revoke; a stop of the MC does, which is why it is not answered as done.

  Where the machine's policy lets no other device connect
  (`HalC2.ManagedPolicy.Limits.remote_refusal/1`), no link or invite is made
  (`{:error, {:policy, message}}`), and what was handed out before is revoked for good as
  this server starts. Clients on this machine need none: they sign in with the MC's own
  token (`HalC2.Web.token/0`) or the desktop app's.
  """

  use GenServer

  require Logger

  alias Exqlite.Sqlite3
  alias HalC2.Auth.Scopes
  alias HalC2.ManagedPolicy.Limits

  @pairing_ttl :timer.minutes(5)
  @session_ttl :timer.hours(24 * 30)
  @dpop_session_ttl :timer.hours(1)
  # The dev credential's session never expires (9999-12-31, the value earlier installs used).
  @dev_expires_at 253_402_300_799_999
  @ticket_ttl :timer.minutes(5)
  # Expired pairing tokens, sessions, tickets and proofs are dropped this often.
  @prune_every :timer.minutes(10)
  # In ms: how long a try at a write waits for the database, how long until the next try,
  # and how long its caller waits for it in all (`ask/3`), which is within the five
  # seconds a `GenServer.call/2` gives up after.
  @brief_wait 100
  @retry_every 250
  @patience 4_000
  # How long this server waits to read, which everyone who asks it something waits with.
  @read_wait 1_000
  # Past `@patience`, so a caller is told what became of its write rather than guessing.
  @call_limit 10_000
  @standard_scopes ~w(orchestration:read orchestration:operate terminal:operate review:write relay:read)
  @admin_scopes @standard_scopes ++ ~w(access:read access:write relay:write)
  @desktop_ttl :timer.hours(24)
  @tickets __MODULE__.Tickets
  # `{{:socket, pid}, session_id}`, `{{:watcher, pid}, entry}` (`HalC2.Watchers`),
  # `{:revision, n}`, the last access-list event's, `{{:refused, id}, revoke}` for each
  # session and pairing link whose revoke is not written yet, `{:unsaved, connections}`
  # (`note_connection/2`), and `{:unready, true}` while sign-ins cannot be judged
  # (`hold_back/1`).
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

  defmodule Unavailable do
    @moduledoc "Raised when the store of sign-ins cannot be read, or written from outside the MC."
    defexception message:
                   "HAL-C2 is busy with a long save, so its sign-ins cannot be read or " <>
                     "changed right now. Try again in a moment.",
                 plug_status: 503
  end

  @doc "What to tell someone whose write was answered with `{:error, reason}` for a long save."
  @spec describe(:busy | :revoke_waits) :: String.t()
  def describe(:busy),
    do: "HAL-C2 is busy with a long save, so nothing was changed. Try again in a moment."

  def describe(:revoke_waits),
    do:
      "Access is blocked from now on, but that is not saved yet: HAL-C2 is busy with a long " <>
        "save. It is saved as soon as that is done. If HAL-C2 stops before then, revoke it again."

  # The sessions of development credentials other than `?1`, the one set now.
  @old_dev_sessions "SELECT id FROM auth_sessions WHERE subject = 'reusable-dev-token' AND id IS NOT ?1"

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
          | {:error, :scope_not_granted | :busy}
          | {:error, :dpop, :replay}
  def exchange(pairing_token, client \\ %{})

  def exchange(pairing_token, client) when is_binary(pairing_token) and is_map(client),
    do: call({:exchange, pairing_token, client})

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
    ready!()
    # Read before the row: once a revoke is written its mark goes, and the row went first.
    refused = refused()

    with_db(HalC2.Store.path(), fn db ->
      case query(
             db,
             "SELECT id, scopes, expires_at, proof_jkt FROM auth_sessions WHERE token_hash = ?1",
             [hash(access_token)]
           ) do
        [[id, scopes, expires_at, jkt]] ->
          if expires_at > now() and id not in refused,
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
  `dpopFailureReason`); the reason is `"unavailable"` when sign-ins cannot be read now,
  which says nothing about the credential.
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
  rescue
    Unavailable -> {:error, "unavailable", nil}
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

  @doc """
  `authenticate/1` without the reason: `{:ok, session}` or `:error`. Raises
  `HalC2.Auth.Unavailable` when sign-ins cannot be read now.
  """
  @spec request_session(Plug.Conn.t()) :: {:ok, map} | :error
  def request_session(%Plug.Conn{} = conn) do
    case authenticate(conn) do
      {:ok, session} -> {:ok, session}
      {:error, "unavailable", _} -> raise Unavailable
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
  `:error` when it has expired or been revoked, `{:error, :busy}` when a long save kept it
  from being written. The MC's own token (`local_session/0`)
  has no row and keeps its expiry.
  """
  @spec renew(map) :: {:ok, integer} | :error | {:error, :busy}
  def renew(%{id: nil, expires_at: expires_at}), do: {:ok, expires_at}
  def renew(%{id: id}), do: call({:renew, id})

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
    close_sockets(revoked)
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
    ready!()
    refused = refused()

    with_db(HalC2.Store.path(), fn db ->
      case query(db, "SELECT scopes, expires_at FROM auth_sessions WHERE id = ?1", [session_id]) do
        [[scopes, expires_at]] ->
          if expires_at > now() and session_id not in refused,
            do: {:ok, Scopes.effective(Scopes.load(scopes))},
            else: :error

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

  @doc """
  Creates a pairing link for a trusted MC operation, with its one-time credential.
  `{:error, :busy}` when a long save kept it from being written.
  """
  def create_pairing_link(input), do: call({:create_link, input})

  @doc """
  Creates a pairing link for an authenticated client. `creator_scopes` must come from
  the client's verified session, never from its request.
  """
  def create_pairing_link(input, creator_scopes),
    do: call({:create_link, input, creator_scopes})

  @doc "Creates a one-time credential usable only by the cluster join protocol."
  def create_cluster_invite, do: call(:create_cluster_invite)

  @doc "Whether a live cluster invite has this public id."
  def cluster_invite?(id), do: call({:cluster_invite, id})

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
    case call({:grant_known, token}) do
      :store ->
        ready!()
        with_db(HalC2.Store.path(), &live_pairing?(&1, token))

      known ->
        known
    end
  end

  def grant_known?(_token), do: false

  @doc """
  Consumes a cluster invite when its HMAC matches `message`. Verification and deletion
  happen in one transaction; an ordinary pairing exchange cannot consume the row.
  """
  def consume_cluster_invite(id, proof, message),
    do: call({:consume_cluster_invite, id, proof, message})

  @doc "`GET /api/auth/pairing-links`."
  def pairing_links, do: call(:links)

  @doc """
  `POST /api/auth/pairing-links/revoke`: whether there was one to revoke, or
  `{:error, :revoke_waits}`, as `revoke_client/1`.
  """
  def revoke_pairing_link(id), do: call({:revoke_link, id})

  @doc "`GET /api/auth/clients`: `AuthClientSession`s, `current` false."
  def clients, do: call(:clients)

  @doc """
  `POST /api/auth/clients/revoke`: whether there was a session to revoke. The session is
  refused and its sockets close from here on, whatever the answer; `{:error,
  :revoke_waits}` when a long save has kept that from being written so far (`describe/1`).
  """
  def revoke_client(id), do: call({:revoke_client, id})

  @doc """
  `POST /api/auth/clients/revoke-others`: every session but `keep`, answered with how many
  or as `revoke_client/1`.
  """
  def revoke_other_clients(keep), do: call({:revoke_others, keep})

  @doc """
  Drops what has expired: pairing tokens, sessions, tickets and DPoP replay records.
  Nothing expired is visible to a reader, so this only bounds what the MC keeps; it
  runs every ten minutes. Returns how many of each it dropped.
  """
  def prune, do: call(:prune)

  @doc """
  Watches the access list under `ref` (`HalC2.Watchers`); replies with its revision and
  snapshot.
  """
  def subscribe(pid, ref \\ nil), do: call({:subscribe, pid, ref})
  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  defp call(request) do
    case GenServer.call(__MODULE__, request, @call_limit) do
      {:error, :unavailable} -> raise Unavailable
      answer -> answer
    end
  end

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

    Process.send_after(self(), :prune, @prune_every)

    # The store is readied before anything else is written, then come the revokes and the
    # connections the last run did not get to write. It may have stopped before it had
    # closed the sockets of a session it refused, so each is refused again.
    refused = :ets.match_object(@live, {{:refused, :_}, :_})
    revokes = for {{:refused, id}, revoke} <- refused, refuse([id], revoke), do: revoke
    waiting = for write <- [:setup | revokes] ++ [:connections], do: entry(write, nil)

    state =
      work_off(%{
        path: HalC2.Store.path(),
        desktop: desktop,
        dev: dev_credential(),
        waiting: waiting
      })

    if waits?(state, :setup), do: hold_back(state)
    {:ok, state}
  end

  @impl true
  def handle_call({:exchange, _token, _client} = write, from, state),
    do: {:noreply, ask(state, write, from)}

  def handle_call(:create_cluster_invite, from, state) do
    input = %{"label" => "Cluster invite"}
    create_link(input, ~w(access:write terminal:operate), from, state, "cluster-invite")
  end

  def handle_call({:cluster_invite, id}, _from, state) when is_binary(id) do
    reading(state, fn ->
      id not in refused() and
        with_db(
          state.path,
          fn db ->
            query(
              db,
              "SELECT 1 FROM auth_pairing WHERE id = ?1 AND kind = 'cluster-invite' AND expires_at > ?2",
              [id, now()]
            ) != []
          end,
          @read_wait
        )
    end)
  end

  def handle_call({:grant_known, token}, _from, state) do
    known =
      cond do
        state.dev != nil and :crypto.hash_equals(hash(token), state.dev.hash) ->
          true

        state.desktop != nil and :crypto.hash_equals(hash(token), state.desktop.hash) ->
          state.desktop.expires_at > now()

        Limits.remote_refusal() != nil ->
          false

        true ->
          :store
      end

    {:reply, known, state}
  end

  def handle_call({:consume_cluster_invite, id, proof, message} = write, from, state)
      when is_binary(id) and is_binary(proof) and is_binary(message),
      do: {:noreply, ask(state, write, from)}

  def handle_call({:create_link, input, creator_scopes}, from, state) do
    case delegated_scopes(Map.get(input, "scopes", @standard_scopes), creator_scopes) do
      {:ok, scopes} -> create_link(input, scopes, from, state)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:create_link, input}, from, state) do
    scopes = Enum.filter(input["scopes"] || @standard_scopes, &(&1 in Scopes.all()))
    create_link(input, scopes, from, state)
  end

  def handle_call(:prune, from, state), do: {:noreply, ask(state, :prune, from)}

  def handle_call(:links, _from, state), do: reading(state, fn -> links(state.path) end)

  def handle_call({:revoke_link, _id} = write, from, state),
    do: {:noreply, ask(state, write, from)}

  def handle_call(:clients, _from, state), do: reading(state, fn -> clients(state) end)

  def handle_call({:renew, id} = write, from, state) do
    if refused?(id),
      do: {:reply, :error, state},
      else: {:noreply, ask(state, write, from)}
  end

  def handle_call({:revoke_client, _id} = write, from, state),
    do: {:noreply, ask(state, write, from)}

  def handle_call({:revoke_others, _keep} = write, from, state),
    do: {:noreply, ask(state, write, from)}

  def handle_call({:subscribe, pid, ref}, _from, state) do
    reading(state, fn ->
      snapshot = %{"pairingLinks" => links(state.path), "clientSessions" => clients(state)}

      entry =
        case :ets.lookup(@live, {:watcher, pid}) do
          [{_, entry}] -> entry
          [] -> nil
        end

      :ets.insert(@live, {{:watcher, pid}, HalC2.Watchers.add_entry(entry, pid, ref)})
      {:ok, revision(), snapshot}
    end)
  end

  # A store that cannot be read is the caller's to hear about (`call/1`), not a crash.
  defp reading(state, fun) do
    ready!()
    {:reply, fun.(), state}
  rescue
    Unavailable -> {:reply, {:error, :unavailable}, state}
  end

  defp create_link(input, scopes, from, state, kind \\ "pairing-link") do
    refusal = Limits.remote_refusal()

    case link_ttl(input["ttlMs"]) do
      _ttl when refusal != nil -> {:reply, {:error, {:policy, refusal}}, state}
      {:ok, ttl} -> {:noreply, ask(state, {:insert_link, input, scopes, ttl, kind}, from)}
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
    if session_exists?(state.path, id, @read_wait) do
      Process.monitor(socket)
      :ets.insert(@live, {{:socket, socket}, id})
      {:noreply, note_connection(state, {id, now(), client})}
    else
      send(socket, {:hal_c2_session_revoked, id})
      {:noreply, state}
    end
  rescue
    # Whether it may stay cannot be read yet, so it is asked again.
    Unavailable ->
      Process.send_after(self(), {:"$gen_cast", {:connected, id, socket, client}}, @retry_every)
      {:noreply, state}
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

  @impl true
  def handle_info(:prune, state) do
    Process.send_after(self(), :prune, @prune_every)
    {:noreply, if(waits?(state, :prune), do: state, else: ask(state, :prune, nil))}
  end

  def handle_info(:work_off, state),
    do: {:noreply, state |> Map.delete(:retrying) |> work_off()}

  # An MC upgraded while it ran: the release before kept these in its state, and timed this.
  def handle_info(:save_connections, state) do
    {earlier, state} = Map.pop(state, :unsaved, [])
    :ets.insert(@live, {:unsaved, earlier ++ unsaved()})
    {:noreply, if(waits?(state, :connections), do: state, else: ask(state, :connections, nil))}
  end

  # A watcher left, or a socket closed (its session may now be offline).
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

  # Notes when a session connected and what its client reported, `{id, at, report}`. A
  # connection a save keeps out of the store waits in ETS, oldest first, and survives a
  # crash of this server, not a stop of the MC.
  defp note_connection(state, {id, _at, _client} = connection) do
    :ets.insert(@live, {:unsaved, unsaved() ++ [connection]})
    state = if waits?(state, :connections), do: state, else: ask(state, :connections, nil)
    # Watchers hear that it is online now, and when it connected once that is noted.
    if unsaved() == [], do: state, else: broadcast(state, client_events(state, id))
  end

  defp unsaved do
    case :ets.lookup(@live, :unsaved) do
      [{_, connections}] -> connections
      [] -> []
    end
  end

  # --- writes that wait their turn ---------------------------------------------

  # Makes `write` now, or once the writes asked for before it are made and no save holds
  # the database. `from` is answered by `@patience` at the latest; nil is this server
  # itself, whose writes wait as long as it takes. Writes are data, not functions, so
  # those waiting outlive an upgrade of this module.
  defp ask(state, write, from) do
    entry = entry(write, from)
    # A revoke asked for again takes the place of the one nobody waits for any more.
    waiting = Enum.reject(waiting(state), &(&1.from == nil and &1.write == write))
    state = Map.put(state, :waiting, waiting ++ [entry])
    state = if waiting == [], do: work_off(state), else: retry_later(state)
    # Writes are made in order, so while any waits this one does.
    if waiting(state) == [], do: state, else: shut_out(state, write, from)
  end

  defp entry(write, from) do
    until = if from, do: System.monotonic_time(:millisecond) + @patience
    %{write: write, from: from, at: now(), until: until}
  end

  # The state of an MC upgraded while it ran has no such key.
  defp waiting(state), do: Map.get(state, :waiting, [])
  defp waits?(state, write), do: Enum.any?(waiting(state), &(&1.write == write))

  defp retry_later(%{retrying: true} = state), do: state

  defp retry_later(state) do
    Process.send_after(self(), :work_off, @retry_every)
    Map.put(state, :retrying, true)
  end

  # Makes the waiting writes in the order they were asked for, until one finds the
  # database held.
  defp work_off(state) do
    state = Map.put(state, :waiting, Enum.flat_map(waiting(state), &still_wanted/1))

    with [entry | rest] <- waiting(state),
         {:done, result} <- try_write(state, entry) do
      state |> Map.put(:waiting, rest) |> written(entry, result) |> work_off()
    else
      [] -> state
      :busy -> retry_later(state)
      {:failed, entry} -> state |> Map.update!(:waiting, &[entry | tl(&1)]) |> retry_later()
    end
  end

  # A caller that has waited long enough is answered, one that is gone needs no answer, and
  # neither's write is made later, but for a revoke, which is.
  defp still_wanted(%{from: nil} = entry), do: [entry]

  defp still_wanted(%{from: {pid, _}, until: until, write: write} = entry) do
    late? = until <= System.monotonic_time(:millisecond)
    gone? = node(pid) == node() and not Process.alive?(pid)

    cond do
      revoke?(write) and (late? or gone?) ->
        GenServer.reply(entry.from, {:error, :revoke_waits})
        [%{entry | from: nil}]

      late? or gone? ->
        GenServer.reply(entry.from, {:error, :busy})
        []

      true ->
        [entry]
    end
  end

  defp revoke?({name, _}), do: name in [:revoke_client, :revoke_others, :revoke_link]
  defp revoke?(_write), do: false

  # What fails for another reason (a full disk) crashes this server, but for the writes a
  # restart makes again (`init/1`), which would crash it for good: a revoke waits as if the
  # database were held, said once in the log, and when a session connected is forgotten.
  defp try_write(state, %{write: write, at: at} = entry) do
    write(state.path, &perform(write, &1, at, state))
  rescue
    Unavailable ->
      :busy

    error ->
      cond do
        write == :connections ->
          Logger.error("when a session connected was not saved: #{Exception.message(error)}")
          {:done, {:ok, [], []}}

        revoke?(write) ->
          if not Map.has_key?(entry, :failed),
            do: Logger.error("a revoke is not saved yet: #{Exception.message(error)}")

          {:failed, Map.put(entry, :failed, true)}

        true ->
          reraise(error, __STACKTRACE__)
      end
  end

  # What a revoke that waits takes away meanwhile: what it names is refused from now on.
  defp shut_out(state, {:revoke_client, id} = write, _from) do
    refuse([id], write)
    state
  end

  defp shut_out(state, {:revoke_link, id} = write, _from) do
    refuse([id], write)
    refuse_pairings(state)
  end

  defp shut_out(state, {:revoke_others, keep}, from) do
    sql = "SELECT id FROM auth_sessions WHERE id IS NOT ?1"
    others = with_db(state.path, &query(&1, sql, [keep]), @read_wait)
    for [id] <- others, do: refuse([id], {:revoke_client, id})
    refuse_pairings(state)
  rescue
    # Whom to shut out cannot be read, so nothing is.
    Unavailable ->
      if from, do: GenServer.reply(from, {:error, :busy})
      Map.update!(state, :waiting, &List.delete_at(&1, -1))
  end

  defp shut_out(state, _write, _from), do: state

  # The pairings asked for before a revoke of links or sessions would still let someone in
  # after it was asked for. Whoever's link is not the one revoked may try again.
  defp refuse_pairings(state) do
    {pairings, waiting} =
      Enum.split_with(
        waiting(state),
        &(is_tuple(&1.write) and elem(&1.write, 0) in [:exchange, :consume_cluster_invite])
      )

    for %{from: from} <- pairings, do: GenServer.reply(from, {:error, :busy})
    Map.put(state, :waiting, waiting)
  end

  defp refuse(ids, revoke) do
    for id <- ids, do: :ets.insert(@live, {{:refused, id}, revoke})
    ids |> drop_tickets() |> close_sockets()
    :ok
  end

  @doc """
  Whether a revoke of the session or pairing link `id` waits to be saved: it is refused
  like one that is gone, though it is listed until then.
  """
  @spec refused?(String.t()) :: boolean
  def refused?(id), do: id in refused()

  # The sessions and pairing links refused because a revoke of them waits.
  defp refused do
    if :ets.whereis(@live) == :undefined,
      do: [],
      else: :ets.select(@live, [{{{:refused, :"$1"}, :_}, [], [:"$1"]}])
  end

  # Before `:setup` is written, sign-ins are judged by the store as it is, or not at all
  # when it lacks what this release reads. A development credential no longer set is
  # refused at once, as `:setup` revokes it.
  defp hold_back(state) do
    old =
      with_db(
        state.path,
        fn db -> if in_format?(db), do: query(db, @old_dev_sessions, [state.dev[:id]]) end,
        @read_wait
      )

    if old,
      do: for([id] <- old, do: refuse([id], {:revoke_client, id})),
      else: :ets.insert(@live, {:unready, true})
  rescue
    Unavailable -> :ets.insert(@live, {:unready, true})
  end

  defp in_format?(db) do
    Enum.all?(@columns, fn {table, column, _} -> column in columns(db, table) end) and
      query(db, "SELECT 1 FROM auth_sessions WHERE id IS NULL LIMIT 1", []) == []
  end

  defp ready! do
    if :ets.whereis(@live) != :undefined and :ets.member(@live, :unready), do: raise(Unavailable)
  end

  # Tells everyone concerned that `write` is in the store: the watchers, then its caller.
  defp written(state, %{write: write, from: from}, {reply, events, revoked}) do
    reply = settle(write, reply)
    # A revoked session's sockets close, and what refused it meanwhile goes with its row.
    revoked |> drop_tickets() |> close_sockets()
    for id <- revoked, do: :ets.delete(@live, {:refused, id})
    state = broadcast(state, events)
    if from, do: GenServer.reply(from, reply)
    state
  end

  defp settle(:setup, reply) do
    :ets.delete(@live, :unready)
    reply
  end

  defp settle(:connections, reply) do
    :ets.delete(@live, :unsaved)
    reply
  end

  defp settle({name, id}, reply) when name in [:revoke_client, :revoke_link] do
    :ets.delete(@live, {:refused, id})
    reply
  end

  # Counted before the tickets of the expired are dropped with them: a ticket never
  # outlives its session, so there would be nothing left to count.
  # Three-element tickets are from before tickets named their route.
  defp settle(:prune, {pairing, sessions, now}) do
    tickets =
      :ets.select_delete(@tickets, [
        {{:_, :"$1", :_, :_, :_}, [{:"=<", :"$1", now}], [true]},
        {{:_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}
      ])

    %{
      pairing: pairing,
      sessions: sessions,
      tickets: tickets,
      proofs: HalC2.Auth.Dpop.prune(),
      exchange_failures: HalC2.Auth.ExchangeLimit.prune()
    }
  end

  defp settle(_write, reply), do: reply

  # What each write does inside its transaction, `at` being when it was asked for:
  # `{reply, events, revoked session ids}`.
  defp perform(:setup, db, _at, state) do
    ensure_schema(db)

    if state.dev do
      exec(
        db,
        """
        INSERT OR IGNORE INTO auth_sessions (token_hash, scopes, label, created_at, expires_at, id, device_type, subject)
        VALUES (?1, ?2, 'Reusable dev token', ?3, ?4, ?5, 'unknown', 'reusable-dev-token')
        """,
        [state.dev.hash, Enum.join(@admin_scopes, " "), now(), @dev_expires_at, state.dev.id]
      )
    end

    old = for [id] <- query(db, @old_dev_sessions, [state.dev[:id]]), do: id
    for id <- old, do: revoke_rows(db, "id = ?1", [id])
    gone = old ++ unpair_devices(db)
    {:ok, removed_clients(gone), gone}
  end

  defp perform(:connections, db, _at, state) do
    connections = unsaved()

    for {id, at, client} <- connections do
      exec(
        db,
        "UPDATE auth_sessions SET last_connected_at = ?1, surface = COALESCE(?3, surface), app_version = COALESCE(?4, app_version) WHERE id = ?2",
        [at, id, client[:surface], client[:app_version]]
      )
    end

    ids = connections |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    {:ok, Enum.flat_map(ids, &client_rows(db, state, &1)), []}
  end

  # The token is spent only if its session is created with it.
  defp perform({:exchange, token, client}, db, _at, state) do
    with {:ok, granted, subject, events} <- grant(db, token, client, state),
         requested = client[:scopes] || granted,
         {_, true} <- {:covered, Scopes.covers?(granted, requested)},
         :ok <- HalC2.Auth.Dpop.claim(client[:proof]) do
      # Desktop restarts forget the previous token, so its session is replaced.
      replaced =
        if subject == "desktop-bootstrap",
          do: revoke_rows(db, "subject = ?1", [subject]),
          else: []

      {reply, created} = create_session(db, requested, subject, client, state)
      {reply, events ++ removed_clients(replaced) ++ created, replaced}
    else
      {:error, :replay} -> {:rollback, {{:error, :dpop, :replay}, [], []}}
      {:error, events} -> {:error, events, []}
      {:covered, false} -> {:rollback, {{:error, :scope_not_granted}, [], []}}
    end
  end

  defp perform({:insert_link, input, scopes, ttl, kind}, db, _at, _state) do
    link = insert_pairing(db, input["label"], scopes, ttl, input["proofKeyThumbprint"], kind)

    listed =
      Map.drop(link, ["credential"])
      |> Map.merge(%{"subject" => input["subject"] || "pairing-link"})
      |> Map.merge(granted(scopes))

    {{:ok, Map.take(link, ~w(id credential label expiresAt))},
     [event("pairingLinkUpserted", listed)], []}
  end

  defp perform({:consume_cluster_invite, id, proof, message}, db, _at, _state) do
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
      {:ok, [event("pairingLinkRemoved", %{"id" => id})], []}
    else
      _ -> {{:error, :link_invalid}, [], []}
    end
  end

  defp perform({:revoke_link, id}, db, _at, _state) do
    revoked = query(db, "DELETE FROM auth_pairing WHERE id = ?1 RETURNING id", [id]) != []
    events = if revoked, do: [event("pairingLinkRemoved", %{"id" => id})], else: []
    {revoked, events, []}
  end

  # From when it was asked for: a session that ran out while its renewal waited was in time.
  defp perform({:renew, id}, db, at, state) do
    renewed =
      query(
        db,
        """
        UPDATE auth_sessions
        SET expires_at = MAX(expires_at, CASE WHEN proof_jkt IS NULL THEN ?2 ELSE ?3 END)
        WHERE id = ?1 AND expires_at > ?4
        RETURNING expires_at
        """,
        [id, at + @session_ttl, at + @dpop_session_ttl, at]
      )

    case renewed do
      [[expires_at]] -> {{:ok, expires_at}, client_rows(db, state, id), []}
      [] -> {:error, [], []}
    end
  end

  defp perform({:revoke_client, id}, db, _at, _state) do
    revoked = revoke_rows(db, "id = ?1", [id])
    {revoked != [], removed_clients(revoked), revoked}
  end

  defp perform({:revoke_others, keep}, db, _at, _state) do
    revoked = revoke_rows(db, "id IS NOT ?1", [keep])
    {length(revoked), removed_clients(revoked), revoked}
  end

  # A session that ran out takes the sockets it opened with it. Watchers are told each
  # client is gone here: the closed sockets' `:DOWN` finds no row left to report.
  defp perform(:prune, db, _at, _state) do
    now = now()

    pairing =
      length(query(db, "DELETE FROM auth_pairing WHERE expires_at <= ?1 RETURNING 1", [now]))

    expired = revoke_rows(db, "expires_at <= ?1", [now])
    {{pairing, length(expired), now}, removed_clients(expired), expired}
  end

  # Every session but the ones made on this machine, and every link and invite: only where
  # the policy the MC started with lets no other device connect.
  defp unpair_devices(db) do
    if Limits.remote_refusal() do
      exec(db, "DELETE FROM auth_pairing", [])
      local = "subject IN ('desktop-bootstrap', 'reusable-dev-token')"
      gone = revoke_rows(db, "subject IS NULL OR NOT #{local}", [])

      if gone != [],
        do: Logger.warning("The machine's managed policy unpaired every device: #{length(gone)}.")

      gone
    else
      []
    end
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

      # One written into the store from outside the MC.
      Limits.remote_refusal() != nil ->
        {:error, []}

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
    refused = refused()

    live =
      query(
        db,
        """
        SELECT id FROM auth_pairing
        WHERE token_hash = ?1 AND (kind IS NULL OR kind = 'pairing-link') AND expires_at > ?2
        """,
        [hash(typed(token)), now()]
      )

    Enum.any?(live, fn [id] -> id not in refused end)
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

    {{:ok, access, div(ttl, 1000), scopes}, client_rows(db, state, id)}
  end

  # The reusable development credential, which `:setup` makes a session of its own in this
  # MC's store (created once; a revoked one comes back on the next start).
  defp dev_credential do
    case Application.get_env(:hal_c2, :dev_auth_token) do
      token when is_binary(token) and token != "" ->
        %{hash: hash(token), id: "dev-auth-" <> hash(token)}

      _ ->
        nil
    end
  end

  defp links(path) do
    with_db(path, &link_rows/1, @read_wait)
  end

  defp link_rows(db) do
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
  end

  # Administrators first, then the connected, then the newest. A client whose session ran
  # out stays listed while a socket it opened is open (`prune_expired/1` closes those).
  defp clients(state) do
    online = online(state)
    open = MapSet.to_list(online)
    marks = Enum.map_join(Enum.with_index(open, 2), ",", fn {_, i} -> "?#{i}" end)
    expired = if open == [], do: "", else: " OR id IN (#{marks})"

    state.path
    |> with_db(
      &session_rows(&1, online, "expires_at > ?1" <> expired, [now() | open]),
      @read_wait
    )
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
  defp close_sockets(ids) do
    if :ets.whereis(@live) != :undefined do
      for [socket, id] <- :ets.match(@live, {{:socket, :"$1"}, :"$2"}),
          id in ids,
          do: send(socket, {:hal_c2_session_revoked, id})
    end
  end

  defp removed_clients(ids), do: for(id <- ids, do: event("clientRemoved", %{"sessionId" => id}))

  # None when the store cannot be read: the next event about the client says the same.
  defp client_events(state, id) do
    with_db(state.path, &client_rows(&1, state, id), @read_wait)
  rescue
    Unavailable -> []
  end

  defp client_rows(db, state, id) do
    for client <- session_rows(db, online(state), "id = ?1", [id]),
        do: event("clientUpserted", client)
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
      unless column in columns(db, table),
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

  defp columns(db, table),
    do: for([_, name | _] <- query(db, "PRAGMA table_info(#{table})", []), do: name)

  # Whether the session is there and no revoke of it waits.
  defp session_exists?(path, id, wait \\ 5_000) do
    ready!()

    id not in refused() and
      with_db(path, &(query(&1, "SELECT 1 FROM auth_sessions WHERE id = ?1", [id]) != []), wait)
  end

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

  defp with_db(path, fun, wait \\ 5_000) do
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "PRAGMA busy_timeout = #{wait}")

    try do
      fun.(db)
    after
      Sqlite3.close(db)
    end
  end

  # Writes what `fun` does, all or nothing: `{:done, result}`, or `:busy` when a save has
  # held the database for `@brief_wait` and `fun` was not run. `fun` returning
  # `{:rollback, result}` rolls its statements back and is done with `result`; an
  # exception in it rolls them back, then propagates.
  defp write(path, fun) do
    with_db(
      path,
      fn db ->
        case Sqlite3.execute(db, "BEGIN IMMEDIATE") do
          :ok -> {:done, commit(db, fun)}
          {:error, reason} -> if busy?(reason), do: :busy, else: unusable!(reason)
        end
      end,
      @brief_wait
    )
  end

  defp commit(db, fun) do
    case fun.(db) do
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

  defp query(db, sql, args) do
    stmt = got!(Sqlite3.prepare(db, sql))
    :ok = Sqlite3.bind(stmt, args)
    rows = got!(Sqlite3.fetch_all(db, stmt))
    Sqlite3.release(db, stmt)
    rows
  end

  defp got!({:ok, value}), do: value

  defp got!({:error, reason}),
    do: if(busy?(reason), do: raise(Unavailable), else: unusable!(reason))

  # SQLite's words for a database another connection holds, and Exqlite's.
  defp busy?(reason), do: to_string(reason) =~ ~r/\Adatabase (table |schema )?(is locked|busy)/i

  @spec unusable!(term) :: no_return
  defp unusable!(reason), do: raise("the store of sign-ins could not be used: #{reason}")

  defp exec(db, sql, args), do: query(db, sql, args) && :ok
end
