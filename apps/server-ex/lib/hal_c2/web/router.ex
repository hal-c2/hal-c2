defmodule HalC2.Web.Router do
  @moduledoc """
  HTTP entry point: environment discovery, pairing and session auth (`HalC2.Auth`), and
  the client WebSocket. A socket needs a WebSocket ticket, or the MC's own access
  token (`HalC2.Web.token/0`) for local tools.
  """

  use Plug.Router

  @cors_headers [
    {"access-control-allow-origin", "*"},
    {"access-control-allow-methods", "GET, POST, OPTIONS"},
    {"access-control-allow-headers",
     "authorization, b3, traceparent, content-type, dpop, x-hal-c2-orchestration-protocol"},
    {"access-control-max-age", "600"}
  ]

  plug :cors
  plug :webhook
  plug :review_proxy
  plug :match
  plug Plug.Parsers, parsers: [:urlencoded], pass: ["*/*"]
  plug :dispatch

  # Clients reach an MC from other origins (the hosted app, another dev server)
  # with bearer tokens rather than cookies, so any origin may call it.
  defp cors(%{method: "OPTIONS"} = conn, _opts),
    do: conn |> merge_resp_headers(@cors_headers) |> send_resp(204, "") |> halt()

  defp cors(conn, _opts), do: merge_resp_headers(conn, @cors_headers)

  # A scheduled task's webhook (`HalC2.ScheduledTasks.WebhookEndpoint`), ahead of the
  # body parser: a signature is made over the bytes as they were sent.
  defp webhook(%{path_info: ["hooks", "scheduled-tasks", id, token]} = conn, _opts),
    do: conn |> HalC2.ScheduledTasks.WebhookEndpoint.call(id, token) |> halt()

  defp webhook(conn, _opts), do: conn

  # Per-review CLIProxyAPI gateway (`HalC2.ReviewSandbox.Gateway`), ahead of the
  # body parser so inference requests and SSE responses stream untouched.
  defp review_proxy(%{path_info: ["review-proxy", token | rest]} = conn, _opts),
    do: conn |> HalC2.ReviewSandbox.Gateway.call(token, rest) |> halt()

  defp review_proxy(conn, _opts), do: conn

  @doc false
  # For the device hub's responses, which `HalC2.Web.Entry` serves before this router.
  def cors_headers, do: @cors_headers

  get "/.well-known/hal-c2/environment" do
    body =
      HalC2.Environment.public_descriptor()
      |> Map.put("mc", Atom.to_string(node()))
      |> Map.put("cluster", cluster())
      |> JSON.encode_to_iodata!()

    conn |> put_resp_content_type("application/json") |> send_resp(200, body)
  end

  # A local tool asks the listener on this home's port to prove it holds the access
  # token before sending it: anything else could be holding the port. Only from
  # loopback, where the token authenticates, so no squatter relays it from elsewhere,
  # and for this connection's own end, so no squatter passes on another listener's.
  get "/.well-known/hal-c2/proof" do
    conn = fetch_query_params(conn)

    case HalC2.Web.local_request?(conn) && conn.query_params do
      false ->
        send_resp(conn, 403, "")

      %{"challenge" => challenge} when byte_size(challenge) in 16..128 ->
        %{address: address, port: port} = get_sock_data(conn)
        proof = HalC2.Web.proof(HalC2.Web.token(), challenge, {address, port})
        body = JSON.encode_to_iodata!(%{"proof" => proof})
        conn |> put_resp_content_type("application/json") |> send_resp(200, body)

      _ ->
        send_resp(conn, 400, "")
    end
  end

  # A pairing link opened in a browser lands here. The MC serves no app, so the
  # page says where the link goes instead of answering "not found".
  get "/" do
    label = HalC2.Environment.descriptor()["label"]

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, """
    <!doctype html><meta charset="utf-8"><title>HAL-C2 MC #{Plug.HTML.html_escape(label)}</title>
    <body style="font:15px system-ui;max-width:34em;margin:4em auto;padding:0 1em;line-height:1.5">
    <h1 style="font-size:1.3em">HAL-C2 MC: #{Plug.HTML.html_escape(label)}</h1>
    <p>This is a pairing link for a HAL-C2 MC. To connect, copy the full address from the
    address bar and paste it into <b>HAL-C2 › Settings › Connections › Add environment</b>.
    A cluster invite goes in <b>Settings › Cluster</b> on the machine that joins.</p>
    <p>Pairing links work once and expire after 5 minutes.</p>
    </body>
    """)
  end

  # The pairing page's own style and script, and the policy that lets only those two
  # run: the page holds a pairing token (in its address), so it loads nothing else.
  @pair_style """
  :root{color-scheme:light dark}
  body{font:16px system-ui;max-width:34em;margin:3em auto;padding:0 1em;line-height:1.5}
  h1{font-size:1.3em}
  #open{display:inline-block;padding:.7em 1.2em;border-radius:.5em;background:#2563eb;color:#fff;font-weight:600;text-decoration:none}
  [hidden]{display:none!important}
  """
  # The token is in the fragment, which only the browser has: the app's link is made here.
  @pair_script """
  var paired = /[#&]token=[^&]/.test(location.hash);
  if (paired) document.getElementById("open").href = "hal-c2://pair?pairingUrl=" + encodeURIComponent(location.href);
  document.getElementById(paired ? "open" : "missing").hidden = false;
  """
  @pair_policy [@pair_script, @pair_style]
               |> Enum.map(&Base.encode64(:crypto.hash(:sha256, &1)))
               |> then(fn [script, style] ->
                 "default-src 'none'; script-src 'sha256-#{script}'; style-src 'sha256-#{style}'; " <>
                   "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
               end)

  # A pairing link (`<address>/pair#token=…`) opened in a browser, as a phone's camera
  # app does with the QR code Settings → Connections shows: the page offers to hand its
  # own address to the HAL-C2 app, which registers `hal-c2://pair` and pairs with it.
  get "/pair" do
    label = Plug.HTML.html_escape(HalC2.Environment.descriptor()["label"])

    conn
    |> put_resp_content_type("text/html")
    |> put_resp_header("content-security-policy", @pair_policy)
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(200, """
    <!doctype html><html lang="en"><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Pair with HAL-C2 MC #{label}</title>
    <style>#{@pair_style}</style>
    <body>
    <h1>Pair this device with #{label}</h1>
    <p>This is a pairing link for the HAL-C2 MC <b>#{label}</b>. It connects the HAL-C2
    app on this device to that machine.</p>
    <p><a id="open" hidden>Open in the HAL-C2 app</a></p>
    <p id="missing" hidden>This address carries no pairing token. Scan the code again, or
    make a new pairing link in <b>HAL-C2 › Settings › Connections</b>.</p>
    <p>Nothing happens? Then the HAL-C2 app is not installed on this device. Install it,
    then scan the code from inside the app, or copy this page's full address and paste it
    there.</p>
    <p>Pairing links work once and expire after 5 minutes.</p>
    <noscript><p>This page needs JavaScript to open the app. Copy its full address and
    paste it into the HAL-C2 app instead.</p></noscript>
    <script>#{@pair_script}</script>
    </body></html>
    """)
  end

  # A page published as a site, for anyone holding its link and nobody else: a link
  # that is not one gets the answer any unknown address gets.
  get "/sites/:space/:token" do
    case HalC2.Space.site(space, token) do
      nil ->
        send_resp(conn, 404, "not found")

      site ->
        conn
        |> site_headers(HalC2.Space.Sites.policy(site))
        |> put_resp_content_type("text/html")
        |> send_resp(200, HalC2.Space.Sites.html(site))
    end
  end

  # A picture in that site, a copy of the site's own: no other image is found by its link.
  get "/sites/:space/:token/:picture" do
    case HalC2.Space.site_picture(space, token, picture) do
      {:ok, file, mime} ->
        conn
        |> site_headers("default-src 'none'; sandbox")
        |> put_resp_content_type(mime, nil)
        |> send_file(200, file)

      :error ->
        send_resp(conn, 404, "not found")
    end
  end

  defp site_headers(conn, policy) do
    @cors_headers
    |> Enum.reduce(conn, fn {name, _}, conn -> delete_resp_header(conn, name) end)
    |> put_resp_header("content-security-policy", policy)
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("x-robots-tag", "noindex")
    |> put_resp_header("cache-control", "no-store")
  end

  # Pairing: exchange a one-time pairing token for a bearer access token, or with a
  # `DPoP` proof for a token bound to the client's key. `scope` asks for fewer scopes.
  # A credential minted for one device key needs that key's proof.
  post "/oauth/token" do
    params = conn.body_params
    ip = conn.remote_ip
    token = params["subject_token"] || ""

    with "urn:ietf:params:oauth:grant-type:token-exchange" <- params["grant_type"],
         "urn:hal-c2:params:oauth:token-type:environment-bootstrap" <-
           params["subject_token_type"],
         {:ok, requested} <- requested_scopes(params["scope"]),
         :ok <- exchange_admitted(ip, token),
         {:ok, proof} <- exchange_proof(conn),
         {:ok, access, expires_in, scopes} <-
           HalC2.Auth.exchange(token, %{
             label: params["client_label"],
             device_type: params["client_device_type"],
             os: params["client_os"],
             user_agent: conn |> get_req_header("user-agent") |> List.first(),
             ip: ip,
             scopes: requested,
             proof_jkt: proof[:thumbprint],
             proof: proof
           }) do
      HalC2.Auth.ExchangeLimit.succeeded(ip)
      HalC2.Auth.ExchangeLimit.grant_succeeded(token)

      json(conn, 200, %{
        "access_token" => access,
        "issued_token_type" => "urn:ietf:params:oauth:token-type:access_token",
        "token_type" => if(proof, do: "DPoP", else: "Bearer"),
        "expires_in" => expires_in,
        "scope" => HalC2.Auth.Scopes.oauth_scope(scopes),
        "permissions" => HalC2.Auth.Scopes.effective(scopes)
      })
    else
      {:limited, retry_after} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> json(429, %{"error" => "temporarily_unavailable"})

      {:error, :invalid_scope} ->
        json(conn, 400, %{"error" => "invalid_scope"})

      {:error, :scope_not_granted} ->
        json(conn, 400, %{"error" => "invalid_scope"})

      # The credential is not spent: the same request may be made again.
      {:error, :busy} ->
        json(conn, 503, %{
          "error" => "temporarily_unavailable",
          "error_description" => HalC2.Auth.describe(:busy)
        })

      {:error, :dpop, reason} ->
        conn
        |> put_resp_header("www-authenticate", "DPoP")
        |> json(401, auth_invalid("invalid_credential", reason))

      _ ->
        json(conn, 400, %{"error" => "invalid_grant"})
    end
  end

  # Failed exchanges are limited per client (#1037). Each attempt is counted before
  # its proof is verified and cleared by a success. Past the limit only an attempt
  # naming a grant Auth knows is looked at further, so a valid pairing still
  # completes (unless its grant's budget is spent; see `HalC2.Auth.ExchangeLimit`)
  # while guesses cost a credential lookup in this request's process
  # (`HalC2.Auth.grant_known?/1`) and no proof verification; that attempt is then
  # counted against the grant's own smaller budget, so bad proofs on a live grant
  # are bounded too.
  defp exchange_admitted(ip, token) do
    with {:limited, _} = limited <- HalC2.Auth.ExchangeLimit.reserve(ip) do
      if HalC2.Auth.grant_known?(token),
        do: HalC2.Auth.ExchangeLimit.reserve_grant(token),
        else: limited
    end
  end

  get "/api/auth/session" do
    auth = HalC2.Environment.auth()

    case request_session(conn) do
      {:ok, session} ->
        %{
          "authenticated" => true,
          "auth" => auth,
          "sessionMethod" => HalC2.Auth.session_method(session.proof_jkt),
          "expiresAt" => iso(session.expires_at)
        }
        |> Map.merge(HalC2.Auth.granted(session.scopes))
        |> then(&json(conn, 200, &1))

      {:error, "unavailable", dpop} ->
        auth_refused(conn, "unavailable", dpop)

      {:error, _reason, _dpop} ->
        json(conn, 200, %{"authenticated" => false, "auth" => auth})
    end
  end

  # A socket ticket; one bought on `/rpc` or `/media` opens only that route, one bought
  # here opens either (`HalC2.Auth.issue_ticket/2`).
  post "/api/auth/websocket-ticket", do: websocket_ticket(conn, nil)
  post "/api/auth/websocket-ticket/rpc", do: websocket_ticket(conn, :rpc)
  post "/api/auth/websocket-ticket/media", do: websocket_ticket(conn, :media)

  # Extends the session's expiry, keeping its token (`HalC2.Auth.renew/1`).
  post "/api/auth/session/renew" do
    with {:ok, session} <- request_session(conn),
         {:ok, expires_at} <- HalC2.Auth.renew(session) do
      json(conn, 200, %{"expiresAt" => iso(expires_at)})
    else
      {:error, reason, dpop} -> auth_refused(conn, reason, dpop)
      :error -> auth_refused(conn, "invalid_credential", nil)
      {:error, :busy} -> auth_waits(conn, :busy)
    end
  end

  # The `hal-c2` MCP server for agents; each thread's agent has its own bearer.
  # Real HTTP traffic enters `HalC2.Mcp.serve/1` directly from `HalC2.Web.Entry`
  # without a router frame on the stack; this clause keeps direct router calls working.
  post "/mcp", do: HalC2.Mcp.serve(conn)

  # No server-initiated stream: every answer comes back on its request.
  get "/mcp", do: send_resp(conn, 405, "")

  # Ends the MCP session the header names, for the credential that opened
  # it; one this MC no longer has is fine.
  delete "/mcp" do
    authorization = conn |> get_req_header("authorization") |> List.first()

    case conn |> get_req_header("mcp-session-id") |> List.first() do
      nil ->
        send_resp(conn, 200, "")

      session_id ->
        case HalC2.Mcp.end_session(authorization, session_id) do
          :ok -> send_resp(conn, 200, "")
          :error -> send_resp(conn, 401, "")
        end
    end
  end

  # Settings → Connections: pairing links and the clients paired with this MC.
  post "/api/auth/pairing-token" do
    with_scope(conn, "access:write", fn session ->
      with {:ok, body} <- json_body(conn),
           {:ok, link} <- HalC2.Auth.create_pairing_link(body, session.scopes),
           do: {200, link}
    end)
  end

  get "/api/auth/pairing-links" do
    with_scope(conn, "access:read", fn _session -> {200, HalC2.Auth.pairing_links()} end)
  end

  post "/api/auth/pairing-links/revoke" do
    with_scope(conn, "access:write", fn _session ->
      with {:ok, %{"id" => id}} <- json_body(conn),
           do: revoked("revoked", HalC2.Auth.revoke_pairing_link(id))
    end)
  end

  get "/api/auth/clients" do
    with_scope(conn, "access:read", fn session ->
      {200,
       for(
         client <- HalC2.Auth.clients(),
         do: %{client | "current" => client["sessionId"] == session.id}
       )}
    end)
  end

  post "/api/auth/clients/revoke" do
    with_scope(conn, "access:write", fn session ->
      case json_body(conn) do
        {:ok, %{"sessionId" => id}} when id == session.id ->
          {403,
           %{
             "_tag" => "EnvironmentOperationForbiddenError",
             "code" => "operation_forbidden",
             "reason" => "current_session_revoke_not_allowed",
             "traceId" => trace_id()
           }}

        {:ok, %{"sessionId" => id}} ->
          revoked("revoked", HalC2.Auth.revoke_client(id))

        error ->
          error
      end
    end)
  end

  post "/api/auth/clients/revoke-others" do
    with_scope(conn, "access:write", fn session ->
      revoked("revokedCount", HalC2.Auth.revoke_other_clients(session.id))
    end)
  end

  defp revoked(_key, {:error, _} = waits), do: waits
  defp revoked(key, answer), do: {200, %{key => answer}}

  # The cluster of this person's machines (`HalC2.Cluster`). Remote joins authenticate
  # the inviter, then carry an encrypted entry and a cluster-only one-time proof.
  get "/api/cluster" do
    with_scope(conn, "access:read", fn _session -> {200, HalC2.Cluster.status()} end)
  end

  # Kept so older clients get a clear refusal and insufficient scopes still fail first.
  # No credential accepted here can admit a member.
  post "/api/cluster/members" do
    with_scope(conn, ["access:write", "terminal:operate"], fn _session ->
      with {:ok, _body} <- json_body(conn),
           do: cluster_answer({:error, :not_an_invite})
    end)
  end

  post "/api/cluster/join/challenge" do
    {status, body} =
      case json_body(conn) do
        {:ok, body} -> cluster_answer(HalC2.Cluster.join_challenge(body))
        _ -> cluster_answer({:error, :invalid_link})
      end

    json(conn, status, body)
  end

  post "/api/cluster/join/admit" do
    {status, body} =
      case json_body(conn) do
        {:ok, body} -> cluster_answer(HalC2.Cluster.join_admit(body))
        _ -> cluster_answer({:error, :invalid_link})
      end

    json(conn, status, body)
  end

  post "/api/cluster/invite" do
    with_scope(conn, ["access:write", "terminal:operate"], fn _session ->
      with {:ok, body} <- json_body(conn), do: cluster_answer(HalC2.Cluster.invite(body))
    end)
  end

  post "/api/cluster/join" do
    with_scope(conn, ["access:write", "terminal:operate"], fn _session ->
      case json_body(conn) do
        {:ok, %{"link" => link}} when is_binary(link) -> cluster_answer(HalC2.Cluster.join(link))
        _ -> {:error, :invalid_body}
      end
    end)
  end

  post "/api/cluster/remove" do
    with_scope(conn, ["access:write", "terminal:operate"], fn _session ->
      case json_body(conn) do
        {:ok, %{"id" => id}} when is_binary(id) -> cluster_answer(HalC2.Cluster.remove(id))
        _ -> {:error, :invalid_body}
      end
    end)
  end

  # A project command of the command line (`HalC2.ProjectCommand`), applied here so
  # clients see it at once: 200 with the lines to print, 422 with why not.
  post "/api/projects/command" do
    with_scope(conn, ["orchestration:operate", "terminal:operate"], fn _session ->
      with {:ok, request} <- json_body(conn) do
        case HalC2.ProjectCommand.perform(request) do
          {:ok, lines} -> {200, %{"lines" => lines}}
          {:error, message} -> {422, %{"message" => message}}
        end
      end
    end)
  end

  # A thread command of the command line (`HalC2.ThreadCommand`) signs in for its own
  # length: an outside MCP credential for the project holding its folder, revoked
  # through `/api/mcp/outside/revoke` when it ends.
  # A full-access credential lets its agent change settings and source control, so only
  # a session that may do both hands one out.
  post "/api/mcp/outside" do
    request = json_body(conn)

    scopes =
      case request do
        {:ok, %{"access" => "full-access"}} ->
          ~w(orchestration:operate terminal:operate settings:write source-control:write)

        _ ->
          ~w(orchestration:operate terminal:operate)
      end

    with_scope(conn, scopes, fn _session ->
      with {:ok, request} <- request do
        case HalC2.ThreadCommand.outside(request) do
          {:ok, credential} -> {200, credential}
          {:error, message} -> {422, %{"message" => message}}
        end
      end
    end)
  end

  post "/api/mcp/outside/revoke" do
    with_scope(conn, ["orchestration:operate", "terminal:operate"], fn _session ->
      with {:ok, request} <- json_body(conn) do
        :ok = HalC2.Mcp.revoke_outside(request["authorization"])
        {204, nil}
      end
    end)
  end

  # Packages `mix hal_c2.plugins.install` just copied in are compiled and loaded.
  post "/api/plugins/rescan" do
    with_scope(conn, ["access:write", "terminal:operate"], fn _session ->
      {200, %{"plugins" => HalC2.Plugins.rescan()}}
    end)
  end

  # Whether a package's code compiles, without enabling it (`plugins.compile`): 200 when
  # it does, 422 with what the compiler found when it does not.
  post "/api/plugins/:id/compile" do
    with_scope(conn, ["access:write", "terminal:operate"], fn _session ->
      case HalC2.Plugins.handle("compile", %{"id" => id}) do
        {:ok, %{"ok" => true} = check} -> {200, check}
        {:ok, check} -> {422, check}
        {:error, %{"_tag" => "PluginNotFound"} = error} -> {404, error}
        {:error, %{} = error} -> {409, error}
        {:error, message} -> {500, %{"message" => message}}
      end
    end)
  end

  # Threads of a T3 Code or earlier HAL-C2 install on this machine, for
  # `HalC2.Import.Picker` (`HalC2.Import.PreviousInstall`).
  get "/api/previous-installs" do
    with_scope(conn, "access:read", fn _session ->
      {200, %{"sources" => HalC2.Import.PreviousInstall.sources()}}
    end)
  end

  post "/api/previous-installs/threads" do
    with_scope(conn, "access:read", fn _session ->
      with {:ok, body} <- json_body(conn),
           do: previous_install_answer(HalC2.Import.PreviousInstall.scan(body))
    end)
  end

  post "/api/previous-installs/import" do
    with_scope(conn, "access:write", fn _session ->
      with {:ok, body} <- json_body(conn), do: {:lines, &previous_install_import(body, &1)}
    end)
  end

  # A pull request's patch, which is large enough to want HTTP rather than the socket.
  post "/api/pull-requests/diff" do
    with_scope(conn, "orchestration:read", fn _session ->
      with {:ok, input} <- json_body(conn) do
        case HalC2.PullRequests.diff_on_project_mc(input) do
          {:ok, result} ->
            {200, result}

          {:error, %{"_tag" => tag} = error} ->
            status = if tag == "PullRequestUnavailableError", do: 503, else: 502
            {status, Map.delete(error, "message")}
        end
      end
    end)
  end

  # The sidebar for a client that loads it before it opens a socket: every MC's rows,
  # and the version each is at, which a shell subscription sends as "have" to be sent
  # only what changed since. Read from the shell's table: no lookup holds it up.
  get "/api/orchestration/shell" do
    with_scope(conn, "orchestration:read", fn _session ->
      %{mcs: mcs, rows: rows} = HalC2.Shell.snapshot()

      {200,
       %{
         "mcs" =>
           for(
             mc <- mcs,
             do: %{
               "mc" => Atom.to_string(mc.mc),
               "environment" => mc.environment,
               "epoch" => mc.epoch,
               "rev" => mc.rev
             }
           ),
         "rows" => for({mc, id, kind, row} <- rows, do: [Atom.to_string(mc), id, kind, row])
       }}
    end)
  end

  # One thread whole, as `hal-c2.threadRows` answers it, read on the MC that has it.
  get "/api/orchestration/threads/:thread_id" do
    with_scope(conn, "orchestration:read", fn _session ->
      rows = HalC2.Shell.query(id: thread_id, kind: "thread")

      not_found =
        {404,
         %{
           "_tag" => "EnvironmentResourceNotFoundError",
           "code" => "not_found",
           "reason" => "thread_not_found",
           "traceId" => trace_id()
         }}

      case Enum.find_value(rows, fn {{mc, _}, {_, row}} -> row["deletedAt"] == nil && mc end) do
        nil ->
          not_found

        mc ->
          # A thread deleted between the lookup and this read is not found, not a crash.
          input = %{"threadId" => thread_id}

          case :erpc.call(mc, HalC2.Rpc, :handle, ["hal-c2.threadRows", input]) do
            {:ok, thread} -> {200, Map.delete(thread, "next")}
            _ -> not_found
          end
      end
    end)
  end

  # Client spans (OTLP JSON), kept in the MC's trace file and handed to the
  # running trace exporters (`HalC2.Traces.accept/1`).
  post "/api/observability/v1/traces" do
    with_scope(conn, "orchestration:operate", fn _session ->
      with {:ok, payload} <- json_body(conn) do
        case HalC2.Traces.accept(payload) do
          :ok -> {204, ""}
          {:error, :export} -> {502, "Trace export failed."}
        end
      end
    end)
  end

  get "/ws" do
    conn = fetch_query_params(conn)

    with :ok <- compatible_protocol(conn.query_params["protocol"]),
         {:ok, session} <- socket_session(conn, conn.query_params) do
      conn
      |> WebSockAdapter.upgrade(
        socket(conn.query_params),
        %{
          session: session,
          client: HalC2.Auth.client_report(conn.query_params),
          trace: socket_trace(conn)
        },
        timeout: 60_000,
        # A frame over this closes the socket with nothing said, so it is above the largest
        # a message may be (`HalC2.ComposerContext.check/1`: 16,000,000 characters of
        # context, at most three bytes each), and one over that is refused in words.
        max_frame_size: 64_000_000
      )
      |> halt()
    else
      {:incompatible, side} ->
        version = HalC2.Web.Protocol.version()

        message =
          if side == "MC",
            do: "Update this MC: it speaks protocol #{version}, older than this client's.",
            else:
              "Update this client to one that supports protocol #{version}, which this MC speaks."

        json(conn, 426, %{
          "code" => "protocol_incompatible",
          "message" => message,
          "protocolVersion" => version
        })

      :error ->
        send_resp(conn, 401, "unauthorized")
    end
  end

  # A client that takes large messages in parts says so (`HalC2.Web.Protocol`).
  defp socket(%{"frameParts" => "1"}), do: HalC2.Web.PartedSocket
  defp socket(_params), do: HalC2.Web.Socket

  # The trace id of the client's attempt, from its W3C `traceparent`.
  defp socket_trace(conn) do
    case get_req_header(conn, "traceparent") do
      [<<_version::binary-size(2), "-", trace::binary-size(32), "-", _rest::binary>> | _] ->
        # Lowercase hex and not all zeros (W3C), as it goes into log lines.
        if trace =~ ~r/\A[0-9a-f]{32}\z/ and trace != String.duplicate("0", 32),
          do: trace

      _ ->
        nil
    end
  end

  # A client names the protocol it speaks (`?protocol=`); the side with the older one is
  # the side to update. One that names none is from before this protocol, as is one
  # whose name is not a number. Checked before the credential: a client that cannot
  # speak to this MC is told to update, not that it is unauthorized.
  defp compatible_protocol(nil), do: {:incompatible, "client"}

  defp compatible_protocol(protocol) do
    ours = HalC2.Web.Protocol.version()

    case Integer.parse(protocol) do
      {theirs, ""} when theirs > ours -> {:incompatible, "MC"}
      {theirs, ""} when theirs < ours -> {:incompatible, "client"}
      {_ours, ""} -> :ok
      _ -> {:incompatible, "client"}
    end
  end

  # Every MC this one knows, so a client paired here can reach all of them.
  defp cluster do
    for {_mc, descriptor} <- HalC2.Shell.environments(),
        do: Map.take(descriptor, ["environmentId", "label"])
  end

  defp cluster_answer(:ok), do: {200, %{}}
  defp cluster_answer({:ok, body}), do: {200, body}

  defp cluster_answer({:error, reason}) do
    {409,
     Map.merge(
       %{"reason" => HalC2.Cluster.reason(reason), "message" => HalC2.Cluster.describe(reason)},
       HalC2.Cluster.detail(reason)
     )}
  end

  # The import's progress a line at a time, then its outcome as the last line.
  defp previous_install_import(body, line) do
    case HalC2.Import.PreviousInstall.import_threads(body, &line.(%{"progress" => &1})) do
      {:ok, answer} -> line.(answer)
      {:error, message} -> line.(%{"message" => message})
    end
  end

  defp previous_install_answer({:ok, body}), do: {200, body}
  defp previous_install_answer({:error, message}), do: {409, %{"message" => message}}

  defp websocket_ticket(conn, use) do
    with {:ok, session} <- request_session(conn),
         {:ok, ticket, expires_at} <- HalC2.Auth.issue_ticket(session, use) do
      json(conn, 200, %{"ticket" => ticket, "expiresAt" => iso(expires_at)})
    else
      {:error, reason, dpop} -> auth_refused(conn, reason, dpop)
      # Revoked since the request was let in.
      :error -> auth_refused(conn, "invalid_credential", nil)
    end
  end

  # The session a socket opens for, or nil for one opened with the MC's own token. A
  # DPoP session's RPC ticket needs a fresh proof of the upgrade request, in the `DPoP`
  # header or, since browsers' sockets cannot set headers, the `dpop` query parameter.
  defp socket_session(conn, %{"wsTicket" => ticket} = params) do
    proof =
      case get_req_header(conn, "dpop") do
        [proof | _] -> proof
        [] -> params["dpop"]
      end

    HalC2.Auth.take_ticket(ticket, proof && {proof, conn.method, request_url(conn)})
  end

  # The MC's own access token, for local tools and development: this machine only.
  defp socket_session(conn, %{"token" => token}),
    do:
      if(
        HalC2.Web.local_request?(conn) and
          Plug.Crypto.secure_compare(token, HalC2.Web.token()),
        do: {:ok, nil},
        else: :error
      )

  defp socket_session(_conn, _), do: :error

  # Runs `fun.(session)` for a bearer whose session has every scope in `scopes`; `fun`
  # returns `{status, body}` or `{:error, reason}`.
  defp with_scope(conn, scopes, fun) do
    scopes = List.wrap(scopes)

    case request_session(conn) do
      {:ok, session} ->
        missing = Enum.find(scopes, &(&1 not in session.permissions))

        if missing == nil do
          case fun.(session) do
            {204, nil} ->
              send_resp(conn, 204, "")

            {status, body} when is_integer(status) and is_binary(body) ->
              send_resp(conn, status, body)

            # A long request that says how far it is: JSON lines, the answer last.
            {:lines, fun} ->
              conn = conn |> put_resp_content_type("application/x-ndjson") |> send_chunked(200)
              fun.(&chunk(conn, [JSON.encode_to_iodata!(&1), "\n"]))
              conn

            {status, body} when is_integer(status) ->
              json(conn, status, body)

            {:error, reason} when reason in [:busy, :revoke_waits] ->
              auth_waits(conn, reason)

            {:error, {:policy, message}} ->
              json(conn, 403, %{
                "_tag" => "EnvironmentRequestInvalidError",
                "message" => message,
                "traceId" => trace_id()
              })

            {:error, _} ->
              json(conn, 400, %{
                "_tag" => "EnvironmentRequestInvalidError",
                "traceId" => trace_id()
              })
          end
        else
          json(
            conn,
            403,
            missing
            |> HalC2.Auth.Scopes.required_error()
            |> Map.merge(%{"code" => "insufficient_scope", "traceId" => trace_id()})
          )
        end

      {:error, reason, dpop} ->
        auth_refused(conn, reason, dpop)
    end
  end

  # A sign-in write a long save held up (`HalC2.Auth.describe/1`).
  defp auth_waits(conn, reason), do: json(conn, 503, %{"message" => HalC2.Auth.describe(reason)})

  # Nothing is wrong with the credential, so a client is not to drop it.
  defp auth_refused(conn, "unavailable", _dpop),
    do: json(conn, 503, %{"message" => Exception.message(%HalC2.Auth.Unavailable{})})

  # A refused DPoP request is challenged for DPoP, whatever the scheme's case
  # (`HalC2.Auth.credential/1` lowercases it, RFC 9110 section 11.1).
  defp auth_refused(conn, reason, dpop) do
    conn =
      case conn |> get_req_header("authorization") |> List.first() |> HalC2.Auth.credential() do
        {"dpop", _} -> put_resp_header(conn, "www-authenticate", "DPoP")
        _ -> conn
      end

    json(conn, 401, auth_invalid(reason, dpop))
  end

  defp auth_invalid(reason, dpop) do
    %{
      "_tag" => "EnvironmentAuthInvalidError",
      "code" => "auth_invalid",
      "reason" => reason,
      "traceId" => trace_id()
    }
    |> then(&if(dpop, do: Map.put(&1, "dpopFailureReason", to_string(dpop)), else: &1))
  end

  # `scope` on a token exchange: space-separated, each one the MC knows.
  defp requested_scopes(nil), do: {:ok, nil}

  defp requested_scopes(scope) do
    requested = String.split(scope)

    if requested != [] and Enum.all?(requested, &(&1 in HalC2.Auth.Scopes.all())),
      do: {:ok, Enum.uniq(requested)},
      else: {:error, :invalid_scope}
  end

  # A DPoP proof on the exchange binds the token to the proof's key.
  defp exchange_proof(conn) do
    case get_req_header(conn, "dpop") do
      [] ->
        {:ok, nil}

      [proof | _] ->
        case HalC2.Auth.Dpop.verify_unclaimed(proof, conn.method, request_url(conn)) do
          {:ok, verified} -> {:ok, verified}
          {:error, reason} -> {:error, :dpop, reason}
        end
    end
  end

  defp json_body(conn) do
    with {:ok, body, _conn} <- read_body(conn),
         {:ok, %{} = decoded} <- JSON.decode(if(body == "", do: "{}", else: body)) do
      {:ok, decoded}
    else
      _ -> {:error, :invalid_body}
    end
  end

  # The session a request authenticates as (`HalC2.Auth.authenticate/1`): `{:ok, session}`
  # or `{:error, reason, dpop_failure}`.
  defp request_session(conn), do: HalC2.Auth.authenticate(conn)

  defp trace_id, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    # Tokens, tickets and links ride in these answers: no browser or proxy keeps them.
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, HalC2.TextJSON.encode_to_iodata!(body, "#{conn.request_path} answer"))
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # Signed URLs are their own authorization. Each names the MC that issued it,
  # which holds the file and checks the signature; this MC only forwards.
  post "/api/attachments/upload/:token" do
    with {:ok, mc} <- HalC2.Attachments.issuer(token),
         {:ok, body, conn} <- read_all(conn, 50 * 1024 * 1024 + 1, []) do
      case remote(mc, HalC2.Attachments, :store, [token, body]) do
        :ok -> send_resp(conn, 204, "")
        {:error, status, message} -> send_resp(conn, status, message)
        _ -> send_resp(conn, 502, "The MC holding this upload is unavailable.")
      end
    else
      :too_large -> send_resp(conn, 413, "The upload is too large.")
      _ -> send_resp(conn, 403, "The link is invalid or expired.")
    end
  end

  # A version's bundle, for a cluster peer holding a one-time link (`HalC2.Upgrade.Source`).
  get "/api/upgrade/:token" do
    case HalC2.Upgrade.Source.take(token) do
      {:ok, path} ->
        conn
        |> put_resp_content_type("application/gzip", nil)
        |> send_file(200, path)

      :error ->
        send_resp(conn, 403, "The link is invalid or expired.")
    end
  end

  # An MC run from a checkout loads what `mix compile` changed since it started
  # (`mix hal_c2.upgrade --dev` with no MC names). An MC run from a release updates to
  # a bundle on this machine instead (`--release`). Only the MC's own token may ask.
  post "/api/dev/reload" do
    bearer = conn |> get_req_header("authorization") |> List.first("")
    body = with {:ok, body} <- json_body(conn), do: body

    cond do
      not HalC2.Web.local_request?(conn) or
          not Plug.Crypto.secure_compare(bearer, "Bearer " <> HalC2.Web.token()) ->
        send_resp(conn, 401, "")

      HalC2.Upgrade.release_root() != nil ->
        case body do
          %{"bundle" => bundle, "version" => version}
          when is_binary(bundle) and is_binary(version) ->
            case HalC2.Upgrade.update_from(bundle, version, body["allowDowngrade"] == true) do
              {:ok, result} -> json(conn, 200, result)
              {:error, %{"reason" => reason}} -> json(conn, 409, %{"reason" => reason})
            end

          _ ->
            send_resp(conn, 404, "")
        end

      true ->
        build =
          case body do
            %{"build" => build} when is_binary(build) -> build
            _ -> nil
          end

        case HalC2.Upgrade.reload_checkout(build) do
          {:ok, report} ->
            names = &Enum.map(&1, fn mod -> inspect(mod) end)

            json(conn, 200, %{
              "changed" => names.(report.changed),
              "needsRestart" => names.(report.needs_restart),
              "lingering" => names.(report.lingering)
            })

          {:error, reason} ->
            json(conn, 409, %{
              "reason" => HalC2.Upgrade.Release.describe(reason)
            })
        end
    end
  end

  # The trailing segment is the file's name, for the client; the token decides what
  # is served, and answers only to the name it was signed with.
  get "/api/assets/:token", do: serve_asset(conn, token, nil)
  get "/api/assets/:token/*name", do: serve_asset(conn, token, Enum.join(name, "/"))

  defp serve_asset(conn, token, name) do
    headers = for {k, v} <- conn.req_headers, k in ["range", "if-range"], into: %{}, do: {k, v}

    with {:ok, mc} <- HalC2.Attachments.issuer(token),
         {:ok, status, resp_headers, body} <-
           remote(mc, HalC2.Attachments, :serve, [token, headers, name]) do
      conn = merge_resp_headers(conn, resp_headers)

      case body do
        {:stream, pid, ref} -> stream_asset(conn, status, pid, ref)
        body -> send_resp(conn, status, body)
      end
    else
      {:error, status, message} -> send_resp(conn, status, message)
      _ -> send_resp(conn, 403, "The link is invalid or expired.")
    end
  end

  defp stream_asset(conn, status, pid, ref) do
    monitor = Process.monitor(pid)
    send(pid, {ref, :start, self()})

    receive do
      {^ref, :chunk, bytes} ->
        conn = send_chunked(conn, status)
        stream_asset_chunk(conn, pid, ref, monitor, bytes)

      {^ref, :done} ->
        Process.demonitor(monitor, [:flush])
        send_chunked(conn, status)

      {^ref, :error, :too_large} ->
        Process.demonitor(monitor, [:flush])
        send_resp(conn, 413, "GitHub media is too large.")

      {^ref, :error, _reason} ->
        Process.demonitor(monitor, [:flush])
        send_resp(conn, 502, "The asset could not be read.")

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        send_resp(conn, 502, "The MC holding this file is unavailable.")
    after
      60_000 ->
        send(pid, {ref, :stop})
        Process.demonitor(monitor, [:flush])
        send_resp(conn, 504, "The asset stream stalled.")
    end
  end

  defp stream_asset_chunk(conn, pid, ref, monitor, bytes) do
    case Plug.Conn.chunk(conn, bytes) do
      {:ok, conn} ->
        send(pid, {ref, :ack})
        stream_asset_chunks(conn, pid, ref, monitor)

      {:error, _} ->
        send(pid, {ref, :stop})
        Process.demonitor(monitor, [:flush])
        conn
    end
  end

  defp stream_asset_chunks(conn, pid, ref, monitor) do
    receive do
      {^ref, :chunk, bytes} ->
        stream_asset_chunk(conn, pid, ref, monitor, bytes)

      {^ref, :done} ->
        Process.demonitor(monitor, [:flush])
        conn

      {^ref, :error, reason} ->
        Process.demonitor(monitor, [:flush])
        abort_asset_stream(reason)

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        abort_asset_stream(reason)
    after
      60_000 ->
        send(pid, {ref, :stop})
        Process.demonitor(monitor, [:flush])
        abort_asset_stream(:stalled)
    end
  end

  # The status line is already out, so a failure mid-body must not end the response
  # normally: the client would take a short body for the whole file. Raising makes
  # Bandit drop the connection instead.
  defp abort_asset_stream(reason),
    do: raise(HalC2.Web.AssetStreamAborted, "asset stream aborted: #{inspect(reason)}")

  defp read_all(conn, left, acc) do
    case read_body(conn, length: min(left, 8_000_000)) do
      {:ok, data, conn} ->
        if byte_size(data) >= left,
          do: :too_large,
          else: {:ok, IO.iodata_to_binary([acc, data]), conn}

      {:more, data, conn} ->
        if byte_size(data) >= left,
          do: :too_large,
          else: read_all(conn, left - byte_size(data), [acc, data])

      {:error, _} = error ->
        error
    end
  end

  defp remote(mc, module, fun, args) do
    :erpc.call(mc, module, fun, args, 60_000)
  catch
    _, _ -> {:error, 502, "The MC holding this file is unavailable."}
  end

  # `/api/device-hub/*` never reaches this router: `HalC2.Web.Entry` serves it, so a
  # route under it here would never match.
  match _ do
    send_resp(conn, 404, "not found")
  end
end
