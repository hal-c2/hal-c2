defmodule HalC2.Test.FakeCliProxyApi do
  @moduledoc """
  CLIProxyAPI's management API (`/v8/management`) and its GitHub release downloads
  (`/releases/v<version>/<file>`), on a loopback port, for the CLIProxyAPI plugin's scenarios.
  `test/support/fake_cli_proxy_api.sh` stands in for the binary; this answers what the
  plugin asks the proxy, in the shapes v8.1.35 gives (`internal/api/server_management_v8.go`).

  `start/0` returns `%{base, port, agent}`; `start/1` takes what starts its server from
  a child spec, for a caller with no ExUnit supervisor (a property case). The scenario
  sets what it holds with `update/2` (`refuse` to refuse every management key with that
  message, `queue` of usage records or `no_usage` to refuse the queue with that message,
  `logs`, `credentials`, `keys`, `access`, `release` files by `v<version>/<file>`, `hold` to keep every release
  download waiting, and `next`, `%{"GET /path" => [{status, body}]}`, answers the next
  requests to a management path gives instead of what it holds) and reads what it was
  asked with `requests/1`. Its one call for agents is `GET /v1/models`: `models` are the
  ids it lists, and `refuse_agents` refuses a client key with that message.
  """
  @behaviour Plug

  import Plug.Conn

  @prefix "/v8/management"

  def start(start_server \\ &ExUnit.Callbacks.start_supervised!(&1, id: make_ref())) do
    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          refuse: nil,
          queue: [],
          logs: [],
          credentials: [],
          oauth: %{},
          plugins: [],
          device_providers: MapSet.new(["kimi", "kimi-ai", "xai", "meta"]),
          in_flight: [],
          config: %{},
          keys: %{},
          access: [],
          models: [],
          refuse_agents: nil,
          version: 1,
          latest: "8.1.35",
          release: %{},
          refuse_keys: nil,
          no_usage: nil,
          hold: false,
          next: %{},
          requests: []
        }
      end)

    server = start_server.({Bandit, plug: {__MODULE__, agent}, port: 0, ip: :loopback})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{base: "http://127.0.0.1:#{port}", port: port, agent: agent, server: server}
  end

  def update(%{agent: agent}, fun), do: Agent.update(agent, fun)
  def get(%{agent: agent}), do: Agent.get(agent, & &1)

  def approve(%{agent: agent}, key) do
    Agent.update(agent, fn state ->
      provider =
        case state.oauth[key] do
          %{"provider" => provider} -> provider
          _ -> "kimi"
        end

      account = %{
        "id" => "#{provider}-user@example.com.json",
        "name" => "#{provider}-user@example.com.json",
        "provider" => provider,
        "email" => "user@example.com",
        "status" => "active",
        "disabled" => false
      }

      %{
        state
        | oauth: Map.put(state.oauth, key, "ok"),
          credentials: state.credentials ++ [account]
      }
    end)
  end

  @doc "What it was asked, oldest first: `%{method, path, query, authorization, body}`."
  def requests(fake), do: Enum.reverse(get(fake).requests)

  @impl true
  def init(agent), do: agent

  @impl true
  def call(conn, agent) do
    conn = fetch_query_params(conn)
    {:ok, text, conn} = read_body(conn)
    body = if text == "", do: nil, else: JSON.decode!(text)

    Agent.update(agent, fn state ->
      request = %{
        "method" => conn.method,
        "path" => conn.request_path,
        "query" => conn.query_params,
        "authorization" => List.first(get_req_header(conn, "authorization")),
        "body" => body
      }

      %{state | requests: [request | state.requests]}
    end)

    # A held download waits until the scenario ends and the server goes with it.
    if hold?(conn, agent), do: receive(do: (:never -> :ok))

    {status, reply, headers} =
      Agent.get_and_update(agent, fn state ->
        case route(conn, body, state) do
          {status, reply, state} -> {{status, reply, []}, state}
          {status, reply, headers, state} -> {{status, reply, headers}, state}
        end
      end)

    conn = Enum.reduce(headers, conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)

    case reply do
      {:raw, bytes} ->
        send_resp(conn, status, bytes)

      reply ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, JSON.encode!(reply))
    end
  end

  defp hold?(%{request_path: "/releases/" <> _}, agent), do: Agent.get(agent, & &1.hold)
  defp hold?(_conn, _agent), do: false

  defp route(%{request_path: "/releases/" <> file}, _body, state) do
    case state.release[file] do
      nil -> {404, {:raw, "Not Found"}, state}
      bytes -> {200, {:raw, bytes}, state}
    end
  end

  defp route(%{request_path: @prefix <> path} = conn, body, state) do
    request = conn.method <> " " <> path

    cond do
      state.refuse && conn |> get_req_header("authorization") |> List.first() != nil ->
        {401, %{"error" => state.refuse}, state}

      match?([_ | _], state.next[request]) ->
        [{status, reply} | rest] = state.next[request]
        {status, reply, %{state | next: Map.put(state.next, request, rest)}}

      true ->
        management(conn.method, path, conn.query_params, body, if_match(conn), state)
    end
  end

  # As v8.1.35 answers a client that is neither Claude Code nor Codex: ids and owners.
  defp route(%{method: "GET", request_path: "/v1/models"}, _body, state) do
    if state.refuse_agents do
      {401, %{"error" => state.refuse_agents}, state}
    else
      data = for id <- state.models, do: %{"id" => id, "object" => "model", "owned_by" => "test"}
      {200, %{"object" => "list", "data" => data}, state}
    end
  end

  defp route(_conn, _body, state), do: {404, %{"error" => "not_found"}, state}

  # Behind the management key like the rest: a refused key completes no sign-in.
  defp callback(body, state) do
    query = URI.decode_query(URI.parse(body["redirect_url"] || "").query || "")
    key = query["state"] || body["state"]

    cond do
      not Map.has_key?(state.oauth, key) ->
        {404, %{"status" => "error", "error" => "unknown or expired state"}, state}

      query["error"] ->
        {200, %{"status" => "ok"}, put_in(state.oauth[key], {"error", query["error"]})}

      query["code"] ->
        provider = body["provider"]

        account = %{
          "id" => "#{provider}-user@example.com.json",
          "name" => "#{provider}-user@example.com.json",
          "provider" => provider,
          "email" => "user@example.com",
          "status" => "active",
          "disabled" => false
        }

        state = %{state | credentials: state.credentials ++ [account]}
        {200, %{"status" => "ok"}, put_in(state.oauth[key], "ok")}

      true ->
        {400, %{"status" => "error", "error" => "code or error is required"}, state}
    end
  end

  defp management("POST", "/oauth/callback", _query, body, _if_match, state),
    do: callback(body, state)

  defp management(
         "GET",
         "/observability/usage/queue",
         _query,
         _body,
         _match,
         %{no_usage: message} = state
       )
       when message != nil,
       do: {404, %{"error" => message}, state}

  defp management("GET", "/observability/usage/queue", query, _body, _match, state) do
    {taken, rest} = Enum.split(state.queue, String.to_integer(query["count"] || "1"))
    {200, taken, %{state | queue: rest}}
  end

  defp management("GET", "/observability/logs", _query, _body, _match, state) do
    reply = %{
      "lines" => state.logs,
      "line-count" => length(state.logs),
      "next-cursor" => "c#{state.version}"
    }

    {200, reply, %{state | logs: []}}
  end

  defp management("DELETE", "/observability/logs", _query, _body, _match, state),
    do: {200, %{"success" => true}, %{state | logs: []}}

  defp management("GET", "/credentials", _query, _body, _match, state),
    do: {200, %{"files" => state.credentials}, state}

  defp management(
         "PATCH",
         "/credentials/status",
         _query,
         %{"name" => name, "disabled" => disabled},
         _match,
         state
       ) do
    credentials =
      Enum.map(
        state.credentials,
        &if(&1["name"] == name, do: %{&1 | "disabled" => disabled}, else: &1)
      )

    {200, %{"status" => "ok"}, %{state | credentials: credentials}}
  end

  defp management("POST", "/credentials/verify", _query, body, _match, state),
    do:
      {200, %{"status" => "ok", "verified" => true},
       update_credential(state, body, fn account ->
         account
         |> Map.put("inference_verified", true)
         |> Map.put("status_message", "Inference verified")
       end)}

  defp management("POST", "/credentials/refresh", _query, body, _match, state),
    do:
      {200, %{"status" => "ok"},
       update_credential(state, body, fn account ->
         account
         |> Map.put("requires_sign_in", false)
         |> Map.put("status", "active")
       end)}

  defp management("POST", "/routing/cooldown/reset", _query, body, _match, state),
    do:
      {200, %{"status" => "ok"},
       update_credential(state, body, fn account ->
         account
         |> Map.put("unavailable", false)
         |> Map.put("next_retry_after", 0)
       end)}

  defp management("DELETE", "/credentials", %{"name" => name}, _body, _match, state),
    do:
      {200, %{"status" => "ok"},
       %{state | credentials: Enum.reject(state.credentials, &(&1["name"] == name))}}

  defp management(
         "GET",
         "/oauth/auth-url",
         %{"provider" => provider} = query,
         _body,
         _match,
         state
       ) do
    key = "st-#{map_size(state.oauth) + 1}"

    url =
      "https://example.invalid/oauth/#{provider}?state=#{key}#{if query["is_webui"], do: "&webui=1"}"

    body =
      if MapSet.member?(state.device_providers, provider) do
        %{
          "status" => "ok",
          "flow" => "device",
          "user_code" => "ABCD-1234",
          "expires_in" => 900,
          "url" => url,
          "state" => key
        }
      else
        %{"status" => "ok", "url" => url, "state" => key}
      end

    session = %{"status" => "wait", "provider" => provider}
    {200, body, put_in(state.oauth[key], session)}
  end

  defp management("GET", "/oauth/status", %{"state" => key}, _body, _match, state) do
    case state.oauth[key] do
      nil -> {200, %{"status" => "error", "error" => "unknown or expired state"}, state}
      {"error", error} -> {200, %{"status" => "error", "error" => error}, state}
      %{"status" => status} -> {200, %{"status" => status}, state}
      status -> {200, %{"status" => status}, state}
    end
  end

  defp management("DELETE", "/oauth/session", %{"state" => key}, _body, _match, state),
    do: {200, %{"status" => "ok"}, %{state | oauth: Map.delete(state.oauth, key)}}

  defp management("GET", "/observability/requests/in-flight", _query, _body, _match, state),
    do: {200, %{"requests" => state.in_flight}, state}

  defp management("GET", "/plugins", _query, _body, _match, state),
    do: {200, %{"plugins" => state.plugins}, state}

  defp management("GET", "/server/latest-version", _query, _body, _match, state),
    do: {200, %{"latest-version" => state.latest}, state}

  defp management("GET", "/config/api-keys", _query, _body, _match, state),
    do: {200, state.keys, [etag(state)], state}

  defp management("GET", "/config/api-keys/" <> provider, _query, _body, _match, state) do
    case state.keys[provider] do
      nil -> {404, %{"error" => "not_found"}, state}
      groups -> {200, groups, [etag(state)], state}
    end
  end

  defp management("PUT", "/config/api-keys/" <> provider, _query, groups, match, state) do
    cond do
      stale?(match, state) ->
        {412, %{"error" => "precondition_failed"}, state}

      state.refuse_keys ->
        {400, %{"error" => "invalid config", "message" => state.refuse_keys}, state}

      true ->
        saved(%{state | keys: Map.put(state.keys, provider, groups)})
    end
  end

  defp management("GET", "/config/access/api-keys", _query, _body, _match, state),
    do: {200, state.access, [etag(state)], state}

  defp management("PUT", "/config/access/api-keys", _query, keys, match, state) do
    if stale?(match, state),
      do: {412, %{"error" => "precondition_failed"}, state},
      else: saved(%{state | access: keys})
  end

  # Like the proxy, a config with no `routing` section has no strategy to read.
  defp management("GET", "/config/routing/strategy", _query, _body, _match, state) do
    case get_in(state.config, ["routing", "strategy"]) do
      nil -> {404, %{"error" => "not_found"}, state}
      strategy -> {200, strategy, [etag(state)], state}
    end
  end

  defp management("PUT", "/config/routing/strategy", _query, body, match, state) do
    strategy = if is_map(body), do: body["strategy"], else: body

    cond do
      stale?(match, state) ->
        {412, %{"error" => "precondition_failed"}, state}

      strategy not in ["round-robin", "weighted-round-robin", "fill-first"] ->
        {400, %{"error" => "invalid routing strategy"}, state}

      true ->
        config =
          Map.update(state.config, "routing", %{"strategy" => strategy}, fn routing ->
            Map.put(routing, "strategy", strategy)
          end)

        saved(%{state | config: config})
    end
  end

  defp management("GET", "/config/" <> section, _query, _body, _match, state) do
    case state.config[section] do
      nil -> {404, %{"error" => "not_found"}, state}
      value -> {200, value, [etag(state)], state}
    end
  end

  defp management(_method, _path, _query, _body, _match, state),
    do: {404, %{"error" => "not_found"}, state}

  defp update_credential(state, selector, fun) do
    credentials =
      Enum.map(state.credentials, fn account ->
        named = is_binary(selector["name"]) and account["name"] == selector["name"]

        indexed =
          selector["auth_index"] != nil and
            to_string(account["auth_index"] || account["index"]) ==
              to_string(selector["auth_index"])

        if named or indexed, do: fun.(account), else: account
      end)

    %{state | credentials: credentials}
  end

  defp saved(state) do
    state = %{state | version: state.version + 1}
    {200, %{"status" => "ok", "config-version" => 8}, [etag(state)], state}
  end

  defp etag(state), do: {"etag", ~s("v#{state.version}")}
  defp stale?(nil, _state), do: false
  defp stale?(match, state), do: match != ~s("v#{state.version}")
  defp if_match(conn), do: conn |> get_req_header("if-match") |> List.first()
end
